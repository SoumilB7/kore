import AppKit
import HostClient
import Observation
import SwiftUI
import Tailnet

@MainActor
package protocol PhoneDevices: AnyObject {
    var phones: [PhoneFacts] { get }
    var addUntil: Date? { get }
    var joined: String? { get }
    var refusals: [DeviceRefusal] { get }
    func openAddWindow()
    func closeAddWindow()
    func rename(_ id: UUID, to name: String)
    func remove(_ id: UUID)
    func setPaused(_ id: UUID, _ paused: Bool)
    func fetchLogs(_ id: UUID, name: String) async -> URL?
    func ask(_ pending: PendingRow)
    var untold: [String] { get }
    var keptOut: [KeptOut] { get }
    func allowAgain(_ kept: KeptOut)
}

extension PhoneDevices {
    package var untold: [String] { [] }
    package var keptOut: [KeptOut] { [] }
    package func allowAgain(_ kept: KeptOut) {}
    package var joined: String? { nil }
}

@MainActor
package protocol BoxClaims: AnyObject {
    func peers() async -> [ClaimPeer]
    func newBox() async -> ClaimPeer?
    func cancel()
    func claim(_ peer: ClaimPeer) async -> Result<DeviceCardInfo, ClaimRefusal>
    func allow(_ peer: ClaimPeer, code: String) async -> Result<String, ClaimRefusal>
}

package struct ClaimPeer: Identifiable, Equatable, Sendable {
    package var name: String
    package var address: String
    package var nodeKey: String
    package var login: String

    package init(name: String, address: String, nodeKey: String, login: String) {
        self.name = name
        self.address = address
        self.nodeKey = nodeKey
        self.login = login
    }

    package var id: String { nodeKey }
}

package struct ClaimRefusal: Error, Equatable, Sendable {
    package var line: String
    package init(_ line: String) { self.line = line }
}

@MainActor @Observable
package final class Devices {
    package static let shared = Devices()

    @ObservationIgnored package var net: (any DevicesNet)? {
        get { netOverride ?? KoreNetSwitch.shared }
        set { netOverride = newValue }
    }
    @ObservationIgnored private var netOverride: (any DevicesNet)?
    @ObservationIgnored package var phones: (any PhoneDevices)?
    @ObservationIgnored package var claims: (any BoxClaims)?
    @ObservationIgnored package var adder: any BoxAdding {
        get { adderOverride ?? BoxList.shared }
        set { adderOverride = newValue }
    }
    @ObservationIgnored package var adderOverride: (any BoxAdding)?
    @ObservationIgnored package var boxes: (@MainActor () -> [BoxFacts])?
    @ObservationIgnored package var macNameOverride: String?
    private(set) var logsNote: String?
    package var claimNote: String?
    @ObservationIgnored package var openURL: @MainActor (URL) -> Void = { StoryHost.open($0) }
    @ObservationIgnored package var openTailscaleApp: @MainActor () -> Void = { Devices.launchTailscale() }
    @ObservationIgnored package var joinRunner: @MainActor (String) -> (any BoxNetJoinRunner)? = { BoxUpgrades.shared.runner(for: $0) }
    @ObservationIgnored package var upgrades: BoxUpgrades? = .shared
    @ObservationIgnored package var lock: @MainActor () -> (read: @Sendable () -> TailnetLock?, sign: @Sendable (String) throws -> Void)? = {
        KoreNetSwitch.shared?.lock
    }
    @ObservationIgnored private let defaults: UserDefaults

    package private(set) var revision = 0
    package private(set) var signingIn = false
    @ObservationIgnored private var signInOpened = false
    package private(set) var nudge = false
    package private(set) var joining: BoxNetJoin?
    @ObservationIgnored private var joinRun: (any BoxNetJoinRunner)?
    package private(set) var popupOpen = false
    package private(set) var signatures: [SignatureRow] = []
    package private(set) var signing: Set<String> = []
    private(set) var signFailed: Set<String> = []

    static let nudgedKey = "koreNetNudged"
    package static let phoneAppURL = URL(string: "https://github.com/SoumilB7/kore/releases/latest")!
    package static let installLine = "curl -fsSL https://github.com/SoumilB7/kore/releases/latest/download/kore-host.sh | sh"

    package init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        KeyChanges.shared.changed = { [weak self] in self?.changed() }
    }

    package func changed() { revision += 1 }

    @ObservationIgnored package var onOpen: @MainActor () -> Void = {}

    func openedPopup() {
        popupOpen = true
        onOpen()
        holdBoxes()
        upgrades?.retryFailed()
    }

    func closedPopup() {
        popupOpen = false
        letGoOfBoxes()
    }

    func openedPane() {
        panes += 1
        guard panes == 1 else { return }
        onOpen()
        holdBoxes()
        upgrades?.retryFailed()
    }

    func closedPane() {
        panes = max(0, panes - 1)
        letGoOfBoxes()
    }

    @ObservationIgnored private var panes = 0

    private func letGoOfBoxes() {
        guard !popupOpen, panes == 0 else { return }
        for connection in popupLinks { connection.release(.keep) }
        popupLinks = []
    }

    @ObservationIgnored private var popupLinks: [HostConnection] = []

    private func holdBoxes() {
        guard popupLinks.isEmpty, net?.facts.on == true else { return }
        for entry in NodeDirectory.shared.all.values where entry.enrolled {
            let key = entry.rekeyed ? entry.id.raw : entry.ssh ?? entry.id.raw
            guard !NetPauses.shared.contains(key) else { continue }
            let connection = BoxList.shared.link(key)
            connection.retain(.keep)
            popupLinks.append(connection)
        }
    }

    @ObservationIgnored private lazy var macName: String = Host.current().localizedName ?? "This Mac"

    package func picture(now: Date = Date()) -> DevicesPicture {
        _ = revision
        let facts = net?.facts ?? NetFacts(on: false, state: .off, status: nil)
        var picture = DevicesPicture.make(
            net: facts, macName: macNameOverride ?? macName, boxes: boxes?() ?? boxFacts(), phones: phones?.phones ?? [], addUntil: phones?.addUntil, refusals: phones?.refusals ?? [],
            signingIn: signingIn, nudge: nudge, now: now)
        if picture.addUntil != nil { picture.joined = phones?.joined }
        if facts.on {
            picture.untold = phones?.untold ?? []
            picture.keptOut = phones?.keptOut ?? []
            picture.keyLines = KeyChanges.shared.lines(now: now) + [KoreNetSwitch.shared?.identities.current?.note].compactMap { $0 }
        }
        return picture
    }

    package func look(now: Date = Date()) -> NetIconLook {
        _ = revision
        guard net?.facts.on == true else { return NetIconLook.of(DevicesPicture(net: .off, macName: macNameOverride ?? macName), now: now) }
        return NetIconLook.of(picture(now: now), now: now)
    }

    private func boxFacts() -> [BoxFacts] {
        let directory = NodeDirectory.shared
        let list = BoxList.shared
        return DevicesPicture.boxKeys(listed: list.boxes.map(\.alias), entries: Array(directory.all.values)).map { box in
            facts(box.key, box.listed.flatMap(list.box), directory)
        }
    }

    package func facts(forBox key: String) -> BoxFacts {
        facts(key, BoxList.shared.box(key), NodeDirectory.shared)
    }

    private func facts(_ key: String, _ box: BoxList.Box?, _ directory: NodeDirectory) -> BoxFacts {
        var facts = BoxFacts(key: key, name: NodeNames.name(key))
        let connection = HostConnection.live(key) ?? box.flatMap { $0.alias == key ? nil : HostConnection.live($0.alias) }
        facts.listed = box?.status
        facts.older = BoxFacts.older(probed: box?.older == true, online: connection?.isOnline == true, linkOlder: connection?.hostOlder == true)
        facts.online = connection?.isOnline ?? false
        facts.route = connection?.route
        facts.linkNode = connection.flatMap { KoreNetSwitch.shared?.linkNode[$0.alias] }
        facts.lastHeard = connection?.lastHeard
        if case .refused(let why)? = connection?.phase { facts.refused = why }
        facts.entry = directory.entry(forKey: key)
        facts.paused = NetPauses.shared.contains(key)
        facts.ownStep = BoxOwnFollow.shared.line(key) ?? facts.entry.flatMap { BoxOwnFollow.shared.line($0.id.raw) }
        facts.pending = connection?.pendingDevices ?? facts.entry?.pending ?? []
        facts.upgrade = upgrades?.facts(key)
        facts.update = BoxUpdates.shared.work[connection?.alias ?? key]
        facts.unsigned = connection?.hostUnsigned
        facts.keyNote = connection?.keyNote
        facts.stateNote = connection?.stateNote
        facts.waitsForOpen = connection?.waitsForNeed ?? false
        return facts
    }

    func setOn(_ on: Bool) {
        net?.set(on)
        if !on {
            phoneWaiting?.cancel()
            phoneWaiting = nil
            signingIn = false
            phones?.closeAddWindow()
        }
        changed()
    }

    package func openAddWindow() {
        phones?.openAddWindow()
        changed()
    }

    @ObservationIgnored private var phoneWaiting: Task<Void, Never>?

    func addPhone() {
        phoneWaiting?.cancel()
        phoneWaiting = nil
        if picture().net.adds { return openAddWindow() }
        if net?.facts.on != true { setOn(true) }
        phoneWaiting = Task { @MainActor [weak self] in
            await Observed.until { [weak self] in
                guard let self, !Task.isCancelled else { return true }
                return self.picture().net.adds || self.net?.facts.on != true
            }
            guard let self, !Task.isCancelled else { return }
            self.phoneWaiting = nil
            if self.picture().net.adds { self.openAddWindow() }
        }
    }

    package func closeAddWindow() {
        phones?.closeAddWindow()
        changed()
    }

    private var signInDone: Bool {
        guard let facts = net?.facts, facts.on else { return true }
        if facts.state == .sidecar { return facts.status?.backendState == .running }
        return facts.own?.signedIn == true && facts.ownSignIn == nil
    }

    package private(set) var signedInNow = false
    @ObservationIgnored private var signedInNowEnd: Task<Void, Never>?

    package func macCue() -> OwnCue? {
        _ = revision
        guard net?.facts.on == true else { return nil }
        return DevicesWords.macCue(picture(), signedInNow: signedInNow)
    }

    package func boxCue(_ key: String) -> OwnCue? {
        _ = revision
        guard net?.facts.on == true, let row = boxRow(key) else { return nil }
        return DevicesWords.boxCue(row)
    }

    func boxRow(_ key: String) -> DeviceRow? {
        var keys: Set<String> = [key, HostConnection.current(key)]
        if let entry = NodeDirectory.shared.entry(forKey: key) {
            keys.insert(entry.id.raw)
            if let ssh = entry.ssh { keys.insert(ssh) }
        }
        return picture().devices.first { $0.kind == .box && keys.contains($0.id) }
    }

    func cueAction(_ cue: OwnCue, box key: String?) {
        switch cue.action {
        case .signIn?: if let key { signInBox(key) } else { signIn() }
        case .cancel?: cancelSignIn()
        case nil: break
        }
    }

    func signInBox(_ key: String) {
        guard let row = boxRow(key) else { return }
        let open = openURL
        BoxOwnFollow.shared.follow(row.id, name: row.name, own: row.own) { open($0) }
        if row.ownPage == nil, row.koreTailnet { relogin(row) }
        changed()
    }

    package func signIn() {
        guard let net, !signingIn else { return }
        signingIn = true
        signInOpened = false
        net.hold(KoreNetSwitch.signInHold, true)
        if let page = net.authURL.flatMap(URL.init(string:)) {
            openURL(page)
            signInOpened = true
        } else {
            net.readStatus()
        }
        Task {
            await Observed.until {
                guard self.signingIn else { return true }
                if !self.signInOpened, let page = self.net?.authURL.flatMap(URL.init(string:)) {
                    self.signInOpened = true
                    self.openURL(page)
                }
                return self.signInDone
            }
            guard signingIn else { return }
            signingIn = false
            net.hold(KoreNetSwitch.signInHold, false)
            showSignedIn()
            if !defaults.bool(forKey: Self.nudgedKey) {
                defaults.set(true, forKey: Self.nudgedKey)
                nudge = true
            }
        }
    }

    package func cancelSignIn() {
        guard signingIn else { return }
        signingIn = false
        net?.hold(KoreNetSwitch.signInHold, false)
    }

    private func showSignedIn() {
        signedInNow = true
        signedInNowEnd?.cancel()
        signedInNowEnd = Task { @MainActor [weak self] in
            await self?.sleepShown()
            guard !Task.isCancelled else { return }
            self?.signedInNow = false
        }
    }

    @ObservationIgnored package var sleepShown: @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(BoxOwnFollow.shownFor)) }

    func nudgeSeen() { nudge = false }

    func openTailscale() { openTailscaleApp() }

    package func restartHelper() {
        net?.restartHelper()
        changed()
    }

    package func renew() {
        if case .sidecar = net?.facts.state, let page = net?.authURL.flatMap(URL.init(string:)) { return openURL(page) }
        openTailscale()
    }

    func getPhoneApp() { openURL(Self.phoneAppURL) }

    package enum Unavailable: Equatable, Sendable {
        case tryAgain
        case installTailscale

        package var title: String {
            switch self {
            case .tryAgain: "Try again"
            case .installTailscale: "Install Tailscale"
            }
        }
    }

    package static let tailscaleURL = URL(string: "https://tailscale.com/download/mac")!

    package static func unavailable(_ why: String) -> Unavailable {
        why.contains(NetEnvironment.noHelper) ? .installTailscale : .tryAgain
    }

    func unavailableAction(_ why: String) {
        switch Self.unavailable(why) {
        case .tryAgain:
            net?.set(false)
            net?.set(true)
            changed()
        case .installTailscale:
            openURL(Self.tailscaleURL)
        }
    }

    package func rename(_ row: DeviceRow, to name: String) {
        switch row.kind {
        case .phone: if let id = UUID(uuidString: row.id) { phones?.rename(id, to: name) }
        case .box:
            NodeDirectory.shared.rename(row.id, to: name)
            KoreNetSwitch.shared?.boxChanged(row.id, name: NodeNames.name(row.id))
        case .mac: break
        }
        changed()
    }

    package func allowAgain(_ kept: KeptOut) {
        phones?.allowAgain(kept)
        changed()
    }

    package func remove(_ row: DeviceRow) {
        switch row.kind {
        case .phone, .mac: if let id = UUID(uuidString: row.id) { phones?.remove(id) }
        case .box:
            BoxList.shared.remove(row.id)
            popupLinks.removeAll(where: \.forgotten)
        }
        changed()
    }

    @ObservationIgnored package var reloginBox: @MainActor (String) -> Void = { BoxUpgrades.shared.relogin($0) }
    package func relogin(_ row: DeviceRow) { reloginBox(row.id) }

    func canForgetSSH(_ row: DeviceRow) -> Bool {
        guard row.kind == .box, row.ssh != nil, DevicesWords.sshNotNeeded(row) != nil else { return false }
        return forgetsSSH?(row.id) ?? (NodeDirectory.shared.entry(forKey: row.id)?.rekeyed == true)
    }

    package func forgetSSH(_ row: DeviceRow) {
        if let forget = forgetSSHRoute { forget(row.id) } else if let route = NodeDirectory.shared.forgetSSH(row.id) {
            HostLog.note(row.id, "ssh route", "forgotten: " + route)
            BoxList.shared.reload()
        }
        changed()
    }

    @ObservationIgnored package var forgetsSSH: (@MainActor (String) -> Bool)?
    @ObservationIgnored package var forgetSSHRoute: (@MainActor (String) -> Void)?

    func boxRoute(_ key: String) -> (line: String, help: String?)? {
        _ = revision
        guard let row = boxRow(key), row.status == .connected, !row.paused, let line = DevicesWords.route(row) else { return nil }
        return (line, DevicesWords.help(row))
    }

    package func setPaused(_ row: DeviceRow, _ paused: Bool) {
        switch row.kind {
        case .phone: if let id = UUID(uuidString: row.id) { phones?.setPaused(id, paused) }
        case .box:
            NetPauses.shared.set(row.id, paused: paused)
            KoreNetSwitch.shared?.boxChanged(row.id, paused: paused)
            if paused { HostConnection.live(row.id)?.takeOffline() } else { HostConnection.live(row.id)?.bringOnline() }
        case .mac: break
        }
        changed()
    }

    package func ask(_ pending: PendingRow) { phones?.ask(pending) }

    package func fetchLogs(_ row: DeviceRow) {
        guard row.kind == .phone, let id = UUID(uuidString: row.id), let phones else { return }
        Task { @MainActor in
            if let file = await phones.fetchLogs(id, name: row.name) {
                StoryHost.reveal([file])
            } else {
                let line = "\(row.name) didn't send its logs. Open Kore on it, then try again."
                logsNote = line
                try? await Task.sleep(for: .seconds(8))
                if logsNote == line { logsNote = nil }
            }
        }
    }

    func readLock() async {
        guard let lock = lock() else {
            signatures = []
            return
        }
        let read = lock.read
        let found = await Task.detached { SignatureRow.rows(read()) }.value
        signatures = found
        signFailed.formIntersection(found.map(\.nodeKey))
    }

    package func sign(_ row: SignatureRow) async {
        guard row.canSign, !signing.contains(row.nodeKey), let lock = lock() else { return }
        signing.insert(row.nodeKey)
        signFailed.remove(row.nodeKey)
        let (sign, key) = (lock.sign, row.nodeKey)
        let ok = await Task.detached { (try? sign(key)) != nil }.value
        signing.remove(row.nodeKey)
        if !ok { signFailed.insert(row.nodeKey) }
        HostLog.note("korenet", "lock sign", "\(row.name) \(ok ? "signed" : "failed")")
        await readLock()
    }

    package func join(_ key: String) {
        if let joining, joining.key == key, !joining.ending.over { return }
        if let running = upgrades?.running(key) {
            joining = running.join
            joinRun = running.runner
            return changed()
        }
        guard let runner = joinRunner(key) else {
            joining = BoxNetJoin.failed(key: key, name: NodeNames.name(key), "KoreNet isn't ready on this Mac yet.", fix: .tryAgain)
            joinRun = nil
            return changed()
        }
        let join = BoxNetJoin(key: key, name: NodeNames.name(key))
        joining = join
        joinRun = runner
        upgrades?.adopt(join, runner)
        runner.start(join)
    }

    var joinRunnerNow: (any BoxNetJoinRunner)? { joinRun }

    package func endJoin() {
        guard let join = joining else { return }
        if !join.ending.over { joinRun?.cancel(join) }
        joining = nil
        joinRun = nil
        changed()
    }

    static func launchTailscale() {
        for id in ["io.tailscale.ipn.macos", "io.tailscale.ipn.macsys"] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                return
            }
        }
    }
}

extension StoryID {
    package enum Net {
        package static let icon = StoryID(.titlebar, "net")
        package static let popup = StoryID(.titlebar, "net.popup")
        package static let tailnet = StoryID(.titlebar, "net.tailnet")
        package static let toggle = popup.part(.toggle)
        package static let add = popup.part(.add)
        package static let closeAdd = popup.part(.close)
        package static let keepBoxes = StoryID(.titlebar, "net.keepboxes")
        package static func sshHint(_ id: String) -> StoryID { StoryID(.titlebar, "net.sshhint", key: id) }
        package static func allowAgain(_ id: String) -> StoryID { StoryID(.titlebar, "net.allowagain", key: id) }
        package static let countdown = StoryID(.titlebar, "net.countdown")
        package static let phoneApp = StoryID(.titlebar, "net.phoneapp")
        package static let searching = StoryID(.titlebar, "net.searching")
        package static let joined = StoryID(.titlebar, "net.joined")
        package static let joinedDone = joined.part(.use)
        package static func row(_ id: String) -> StoryID { StoryID(.titlebar, "net.device", key: id) }
        package static func more(_ id: String) -> StoryID { row(id).part(.chevron) }
        package static func rename(_ id: String) -> StoryID { row(id).part(.field) }
        package static func pending(_ key: String) -> StoryID { StoryID(.titlebar, "net.pending", key: key) }
        package static func sign(_ key: String) -> StoryID { pending(key).part(.use) }
        package static let line = StoryID(.titlebar, "net.line")
        package static let lineAction = line.part(.use)
        package static let card = StoryID(.welcome, "net.card")
        package static let allow = card.part(.allow)
        package static let deny = card.part(.deny)
        package static let cardClose = card.part(.close)
        package static let claimCode = card.part(.field)
        package static let sheet = StoryID(.welcome, "net.join")
        package static func sheetButton(_ name: String) -> StoryID { StoryID(.welcome, "net.join.button", key: name) }
        package static let welcomeAdd = StoryID(.welcome, "net.add")
        package static func welcomePeer(_ key: String) -> StoryID { StoryID(.welcome, "net.add.peer", key: key) }
        package static let newBox = StoryID(.welcome, "net.add.newbox")
        package static let useSSH = StoryID(.welcome, "net.add.ssh")
        static let newBoxPopup = StoryID(.welcome, "net.newbox")
        package static let copyInstall = newBoxPopup.part(.copy)
        package static let boxField = StoryID(.titlebar, "net.addbox.field")
        package static func boxHost(_ host: String) -> StoryID { StoryID(.titlebar, "net.addbox.host", key: host) }
        package static let boxLine = StoryID(.titlebar, "net.addbox.line")
        package static let boxLineAction = boxLine.part(.use)
        package static let joinLine = StoryID(.welcome, "net.joinline")
        package static let newBoxTurnOn = StoryID(.welcome, "net.newbox.turnon")
        package static let authKeyField = StoryID(.welcome, "net.join.authkey")
    }
}
