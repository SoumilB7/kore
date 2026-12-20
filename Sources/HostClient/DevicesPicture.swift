import Foundation
import KoreTrust
import LinkProtocol
import Observation
import Tailnet

package struct DevicesPicture: Equatable, Sendable {
    package enum Net: Equatable, Sendable {
        case off
        case starting
        case running
        case stopped
        case signedOut
        case notJoined
        case unavailable(String)

        package var adds: Bool { self == .running }
        package var tailscaleOff: Bool { self == .stopped || self == .signedOut }
    }

    package var net: Net
    package var macName: String
    var tailnetName: String?
    package var macKeyExpiry: Date?
    package var lockedOut = false
    package var devices: [DeviceRow] = []
    package var pending: [PendingRow] = []
    package var addUntil: Date?
    package var refusals: [DeviceRefusal] = []
    package var joined: String?
    package var untold: [String] = []
    package var keptOut: [KeptOut] = []
    package var keyLines: [String] = []
    package var helperStops = false
    package var signingIn = false
    package var ownSignIn = false
    package var usingTailscale = false
    package var own: NetNodeWire.Own?
    package var nudge = false

    package init(net: Net, macName: String) {
        self.net = net
        self.macName = macName
    }

    package func addOpen(at now: Date) -> Bool { addUntil.map { now < $0 } ?? false }
}

package struct DeviceRow: Identifiable, Equatable, Sendable {
    package enum Kind: String, Sendable { case mac, box, phone }

    package enum Status: Equatable, Sendable {
        case connected
        case offline
        case needsAllow
        case needsUpdate
        case stopped
        case notSetUp
        case unknown
    }

    package enum Route: Equatable, Sendable {
        case tailnet
        case ssh
        case relayed
    }

    package var id: String
    package var kind: Kind
    package var name: String
    package var status: Status
    package var route: Route?
    package var lastSeen: Date?
    package var waitsForOpen = false
    package var presence: String?
    package var keyExpiry: Date?
    package var paused = false
    package var canJoin = false
    package var enrolled = false
    package var needsTailscale = false
    package var tailscaleOff = false
    package var macOS = false
    package var koreTailnet = false
    package var identityChanged = false
    var identityPrints: String?
    var upgrading: String?
    package var upgradeNote: String?
    package var upgradeFix: BoxFix?
    package var joinedAt: Date?
    package var update: String?
    package var unsigned: String?
    package var keyNote: String?
    package var stateNote: String?
    package var own: NetNodeWire.Own?
    package var ownStep: String?
    package var ownPage: String? { own.flatMap { $0.signedIn ? nil : $0.page } }
    package var ssh: String?
    var tailnetName: String?
    package var node: String?

    package init(id: String, kind: Kind, name: String, status: Status, route: Route? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.status = status
        self.route = route
    }

    package var down: Bool { kind == .box && !paused && ![.connected, .unknown, .notSetUp].contains(status) }
}

package struct PendingRow: Identifiable, Equatable, Sendable {
    package var device: PendingDevice
    package var box: String
    package var at: String

    package init(device: PendingDevice, box: String, at: String) {
        self.device = device
        self.box = box
        self.at = at
    }

    package var id: String { device.nodeKey }
    package var name: String { device.name }
    package var kind: DeviceRow.Kind {
        switch device.kind {
        case .mac?: .mac
        case .box?: .box
        case .phone?, nil: .phone
        }
    }
}

package struct DeviceRefusal: Equatable, Sendable {
    package var name: String
    package var tag: String
    package var why: String?

    package init(name: String, tag: String) {
        self.name = name
        self.tag = tag
    }

    package init(name: String, why: String) {
        self.name = name
        tag = ""
        self.why = why
    }

    package var line: String { "\(name) can't join · " + (why ?? "it's tagged") }
    package var help: String {
        why == nil ? "Give \(tag) the Kore grant in your tailnet policy" : "A device can't join under a name that reads like another's: rename it and join again"
    }
}

package struct PhoneFacts: Equatable, Sendable {
    package var id: UUID
    package var name: String
    package var connected: Bool
    package var presence: String?
    package var lastSeen: Date?
    package var paused: Bool
    package var nodeKeys: [String]
    package var kind: DeviceRow.Kind = .phone

    package init(
        id: UUID, name: String, connected: Bool, presence: String? = nil, lastSeen: Date? = nil, paused: Bool = false, nodeKeys: [String] = [],
        kind: DeviceRow.Kind = .phone
    ) {
        self.kind = kind
        self.id = id
        self.name = name
        self.connected = connected
        self.presence = presence
        self.lastSeen = lastSeen
        self.paused = paused
        self.nodeKeys = nodeKeys
    }
}

package struct BoxFacts: Equatable, Sendable {
    package var key: String
    package var name: String
    package var listed: BoxList.Status?
    package var older = false
    package var online = false
    package var route: HostRoute?
    package var linkNode: String?
    package var lastHeard: Date?
    package var refused: HostConnection.Refused?
    package var entry: NodeDirectory.Entry?
    package var paused = false
    package var pending: [PendingDevice] = []
    package var upgrade: BoxUpgradeFacts?
    package var update: BoxUpdates.Work?
    package var ownStep: String?
    package var unsigned: String?
    package var keyNote: String?
    package var stateNote: String?
    package var waitsForOpen = false

    package init(key: String, name: String) {
        self.key = key
        self.name = name
    }
}

extension BoxFacts {
    package static func older(probed: Bool, online: Bool, linkOlder: Bool) -> Bool { online ? linkOlder : probed || linkOlder }
}

package struct NetFacts: Equatable, Sendable {
    package var on: Bool
    package var state: NetState
    package var status: TailnetStatus?
    package var ownSignIn: String?
    package var own: NetNodeWire.Own?
    package var helperStops = false

    package init(on: Bool, state: NetState, status: TailnetStatus?, ownSignIn: String? = nil, own: NetNodeWire.Own? = nil, helperStops: Bool = false) {
        self.helperStops = helperStops
        self.on = on
        self.state = state
        self.status = status
        self.ownSignIn = ownSignIn
        self.own = own
    }
}

extension DevicesPicture {
    package static let coolDown: TimeInterval = 600
    package static let pendingCap = 8
    package static let expirySoon: TimeInterval = 7 * 86400

    package static func make(
        net: NetFacts, macName: String, boxes: [BoxFacts], phones: [PhoneFacts], addUntil: Date?, refusals: [DeviceRefusal], signingIn: Bool,
        nudge: Bool, now: Date
    ) -> DevicesPicture {
        var picture = DevicesPicture(net: Self.net(net), macName: macName)
        guard net.on else {
            for box in boxes where box.listed != nil {
                var row = DeviceRow(id: box.key, kind: .box, name: box.name, status: boxStatus(box), route: .ssh)
                row.ssh = sshRoute(box)
                row.paused = box.paused
                row.update = updateLine(box)
                row.upgradeFix = updateFix(box)
                row.lastSeen = box.lastHeard
                picture.devices.append(row)
            }
            return picture
        }
        let status = net.on ? net.status : nil
        picture.tailnetName = status?.selfNode?.hostName.flatMap { $0.isEmpty ? nil : $0 }
        picture.macKeyExpiry = status?.selfNode?.keyExpiry
        picture.lockedOut = status?.lockedOut ?? false
        picture.ownSignIn = net.on && net.ownSignIn != nil
        picture.usingTailscale = net.on && net.state == .installed
        picture.own = net.own
        picture.helperStops = net.helperStops
        picture.signingIn = signingIn && (picture.net == .notJoined || picture.ownSignIn)
        picture.nudge = nudge && picture.net == .running
        if net.on, picture.net.adds {
            picture.addUntil = addUntil.flatMap { now < $0 ? $0 : nil }
            if picture.addUntil != nil { picture.refusals = refusals }
        }
        let peers = status?.peers ?? []
        func peer(_ key: String?) -> TailnetStatus.Peer? { key.flatMap { k in peers.first { $0.publicKey == k } } }
        for box in boxes {
            var row = DeviceRow(id: box.key, kind: .box, name: box.name, status: boxStatus(box))
            let linkPeer = box.online && box.route == .net ? peer(box.linkNode) : nil
            let tailnetPeer = net.on ? linkPeer ?? peer(box.entry.flatMap { $0.nodeKey ?? $0.lastNodeKey }) : nil
            row.ssh = sshRoute(box)
            row.tailnetName = net.state == .installed ? "Tailscale" : "Kore's tailnet"
            let reached = linkPeer ?? (box.entry?.knownKeys ?? []).lazy.compactMap { peer($0) }.first { $0.online } ?? tailnetPeer
            row.node = reached.map { peer in ([peer.hostName] + Array(peer.tailscaleIPs.filter { !$0.contains(":") }.prefix(1))).filter { !$0.isEmpty }.joined(separator: " · ") }
            row.paused = box.paused
            row.waitsForOpen = box.waitsForOpen && row.status == .offline
            row.keyExpiry = tailnetPeer?.keyExpiry
            row.lastSeen = tailnetPeer?.lastSeen ?? box.lastHeard
            row.canJoin = net.on && picture.net == .running && box.entry?.on != true && box.listed != nil
            row.tailscaleOff = box.entry.map { $0.on && !$0.listening } ?? false
            row.identityChanged = box.entry?.identityChanged ?? false
            if row.identityChanged, let entry = box.entry {
                row.identityPrints = "was \(KeyPrint.groups(entry.identityKey))" + (entry.changedKey.map { " · now \(KeyPrint.groups($0))" } ?? "")
            }
            row.enrolled = box.entry?.enrolled ?? false
            row.update = updateLine(box)
            row.unsigned = box.online ? box.unsigned : nil
            row.keyNote = box.online ? box.keyNote : nil
            row.stateNote = box.online ? box.stateNote : nil
            if net.on, let upgrade = box.upgrade {
                row.upgrading = upgrade.working
                row.upgradeNote = upgrade.note
                row.upgradeFix = upgrade.fix
                row.joinedAt = upgrade.joinedAt
            }
            row.macOS = box.entry?.macOS ?? false
            row.koreTailnet = box.entry?.tailnet == "kore"
            row.own = box.entry?.own
            row.ownStep = net.on ? box.ownStep : nil
            if row.upgradeFix == nil { row.upgradeFix = updateFix(box) }
            if row.tailscaleOff, row.upgradeFix == nil, !row.macOS, !row.koreTailnet { row.upgradeFix = .copy(BoxNetJoin.sudoLine) }
            if box.online {
                switch box.route {
                case .net?:
                    row.route = tailnetPeer?.relayed == true ? .relayed : .tailnet
                    if linkPeer == nil, tailnetPeer?.online == false, row.status == .connected { row.status = .offline }
                case .ssh?: row.route = .ssh
                case nil: row.route = nil
                }
            } else if let entry = box.entry, entry.enrolled, entry.nodeKey != nil, picture.net == .running {
                row.route = .tailnet
                if tailnetPeer?.online == false, row.status == .connected { row.status = .offline }
            } else {
                row.route = .ssh
            }
            picture.devices.append(row)
        }
        for phone in phones {
            var row = DeviceRow(id: phone.id.uuidString.lowercased(), kind: phone.kind, name: phone.name, status: phone.connected ? .connected : .offline)
            row.paused = phone.paused
            row.presence = phone.connected ? phone.presence : nil
            row.lastSeen = phone.lastSeen
            row.keyExpiry = phone.nodeKeys.lazy.compactMap { key in peers.first { $0.publicKey == key }?.keyExpiry }.first
            row.needsTailscale = picture.net.tailscaleOff
            if row.needsTailscale { row.status = .offline }
            picture.devices.append(row)
        }
        var seen = Set<String>()
        var waiting: [PendingRow] = []
        let allowed = Set(phones.map(\.id))
        for box in boxes {
            for device in box.pending
            where now.timeIntervalSince(device.lastSeen) < coolDown && !(device.device.map(allowed.contains) ?? false) && seen.insert(device.nodeKey).inserted {
                waiting.append(PendingRow(device: device, box: box.key, at: box.name))
            }
        }
        picture.pending = Array(waiting.sorted { $0.device.lastSeen > $1.device.lastSeen }.prefix(pendingCap))
        return picture
    }

    package struct BoxKey: Equatable, Sendable {
        package var key: String
        package var listed: String?

        package init(_ key: String, listed: String? = nil) {
            self.key = key
            self.listed = listed
        }
    }

    package static func boxKeys(listed: [String], entries: [NodeDirectory.Entry]) -> [BoxKey] {
        var rekeyed: [String: String] = [:]
        for entry in entries where entry.rekeyed {
            if let ssh = entry.ssh, rekeyed[ssh] == nil { rekeyed[ssh] = entry.id.raw }
        }
        var seen = Set<String>()
        var out: [BoxKey] = []
        for alias in listed {
            let key = NodeDirectory.isNodeKey(alias) ? alias : rekeyed[alias] ?? alias
            if seen.insert(key).inserted { out.append(BoxKey(key, listed: alias)) }
        }
        for entry in entries.sorted(by: { $0.id.raw < $1.id.raw }) where entry.enrolled {
            if !entry.rekeyed, let ssh = entry.ssh, seen.contains(ssh) { continue }
            if seen.insert(entry.id.raw).inserted { out.append(BoxKey(entry.id.raw)) }
        }
        return out
    }

    static func sshRoute(_ box: BoxFacts) -> String? {
        if let entry = box.entry { return entry.ssh }
        return NodeDirectory.isNodeKey(box.key) ? nil : box.key
    }

    static func net(_ facts: NetFacts) -> Net {
        guard facts.on else { return .off }
        switch facts.state {
        case .off: return .off
        case .choosing: return .starting
        case .installed: return .running
        case .stopped: return .stopped
        case .signedOut: return .signedOut
        case .unavailable(let why): return .unavailable(why)
        case .sidecar:
            guard let status = facts.status else { return .starting }
            return status.backendState == .running ? .running : .notJoined
        }
    }

    static func updateLine(_ box: BoxFacts) -> String? {
        switch box.listed {
        case .working(let step)?: return step
        case .failed(let why, _)? where boxStatus(box) == .needsUpdate: return why
        default: return box.update.map { $0.done == nil ? "Updating \(box.name)…" : "updated to \($0.to)" }
        }
    }

    static func updateFix(_ box: BoxFacts) -> BoxFix? {
        guard !box.paused, boxStatus(box) == .needsUpdate, box.update.map({ $0.done != nil }) ?? true else { return nil }
        switch box.listed {
        case .working?: return nil
        case .failed(_, let fix?)?:
            switch fix {
            case .updateAnyway, .updateOlder: return fix
            default: return .update
            }
        default: return .update
        }
    }

    static func boxStatus(_ box: BoxFacts) -> DeviceRow.Status {
        if box.online { return box.older ? .needsUpdate : .connected }
        if box.waitsForOpen, box.refused == nil { return .offline }
        switch box.refused {
        case .auth?, .oldKey?: return .needsAllow
        case .version?: return .needsUpdate
        case .replaced?, .paused?: return .offline
        case nil: break
        }
        switch box.listed {
        case .ready?: return box.older ? .needsUpdate : .connected
        case .noGrant?: return .needsAllow
        case .stale?: return .needsUpdate
        case .stopped?: return .stopped
        case .notSetUp?: return .notSetUp
        case .unreachable?, .failed?: return .offline
        case .unknown?, .probing?, .working?: return .unknown
        case nil: return box.entry?.nodeKey != nil ? .unknown : .offline
        }
    }
}

package enum DevicesWords {
    package static let signIn = "Sign in to Kore's tailnet"
    package static func joined(_ name: String) -> String { name + " joined" }
    static let finishSignIn = "Finish signing in — it's open in your browser"

    package static func remove(_ name: String, kind: DeviceRow.Kind, enrolled: Bool) -> String {
        kind == .box && !enrolled ? "Forget \(name) on this Mac" : "Remove \(name) from KoreNet"
    }

    package static func ago(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if seconds < 3 * 3600 { return "\(Int(seconds / 3600)) h ago" }
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(Locale(identifier: "en_GB"))) }
        return date.formatted(.dateTime.day().month(.abbreviated).locale(Locale(identifier: "en_GB")))
    }

    package static func expiresIn(_ date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 60 { return "now" }
        if seconds < 3600 { return "in \(Int(seconds / 60)) min" }
        if seconds < 86400 { return "in \(Int(seconds / 3600)) h" }
        let days = Int(seconds / 86400)
        return days == 1 ? "in 1 day" : "in \(days) days"
    }

    package static func detail(_ row: DeviceRow, now: Date) -> String? {
        if row.paused { return "taken offline" }
        if row.identityChanged { return "may be an attack · its identity changed" }
        if row.needsTailscale { return "needs Tailscale on" }
        if let step = row.ownStep { return step }
        if let upgrading = row.upgrading { return upgrading }
        if let update = row.update { return update }
        if let key = row.keyNote { return key }
        if let state = row.stateNote { return state }
        if let at = row.joinedAt, now.timeIntervalSince(at) < Double(BoxUpgrades.shownFor.components.seconds) { return "on KoreNet" }
        if let own = row.own, !own.signedIn, row.status != .offline { return ownOut }
        if let note = row.upgradeNote { return note }
        switch row.status {
        case .needsAllow: return "hasn't allowed this Mac"
        case .needsUpdate: return "needs an update"
        case .stopped: return "kore-host stopped"
        case .notSetUp: return "not set up"
        case .offline: return row.waitsForOpen ? waitsForOpen : away(row, now: now)
        case .unknown where row.tailscaleOff, .connected where row.tailscaleOff:
            if row.koreTailnet { return "Sign in for \(row.name)" }
            return row.macOS ? BoxNetJoin.openLine(row.name) : "Tailscale is off on \(row.name)"
        case .unknown: return row.route == .ssh ? route(row) : nil
        case .connected: break
        }
        if let expiry = row.keyExpiry, expiry.timeIntervalSince(now) < DevicesPicture.expirySoon { return "key expires " + expiresIn(expiry, now: now) }
        if row.kind == .box, let by = row.unsigned { return "unsigned build from \(by)" }
        if row.kind == .box { return route(row) }
        switch row.route {
        case .ssh?: return "via SSH"
        case .relayed?: return "relayed"
        case .tailnet?, nil: break
        }
        return row.presence.map { "in " + $0 }
    }

    package static func route(_ row: DeviceRow) -> String? {
        switch row.route {
        case .tailnet?: return row.tailnetName ?? "tailnet"
        case .relayed?: return (row.tailnetName ?? "tailnet") + " · relayed"
        case .ssh?: return row.ssh.map(NodeDirectory.sshRoute) ?? "SSH"
        case nil: return nil
        }
    }

    package static func sshNotNeeded(_ row: DeviceRow) -> String? {
        guard row.kind == .box, row.status == .connected, row.route == .tailnet || row.route == .relayed, let ssh = row.ssh else { return nil }
        return NodeDirectory.sshRoute(ssh) + " · not needed now; \(row.tailnetName ?? "the tailnet") carries \(row.name)"
    }

    package static let waitsForOpen = "offline · reconnects when opened"

    package static func away(_ row: DeviceRow, now: Date) -> String {
        let word = row.kind == .phone ? "asleep" : "offline"
        return row.lastSeen.map { word + " since " + since($0, now: now) } ?? word
    }

    package static func since(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let locale = Locale(identifier: "en_GB")
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)) }
        return date.formatted(.dateTime.day().month(.abbreviated).locale(locale))
    }

    package static func help(_ row: DeviceRow, hint: Bool = true) -> String? {
        var lines: [String] = []
        if row.identityChanged {
            lines.append("This may be an attack: \(row.name) shows another identity key, so Kore won't use it.")
            if let prints = row.identityPrints { lines.append(prints) }
            lines.append("Check the key kore-host status shows on the box, then Forget and set up again.")
        }
        if row.kind == .box, row.status == .connected, row.route == .tailnet || row.route == .relayed, let node = row.node {
            lines.append(([node] + [route(row).map { "via " + $0 }].compactMap { $0 }).joined(separator: " · "))
        }
        if hint, let hint = sshNotNeeded(row) { lines.append(hint) }
        if row.route == .relayed, row.status == .connected { lines.append("UDP is blocked there, so syncs run slower") }
        if let own = row.own { lines.append(own.line) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    package static let ownOut = "Kore's tailnet signed out · Sign in"

    package static func macNeedsSignIn(_ picture: DevicesPicture) -> Bool {
        if picture.net == .notJoined || picture.ownSignIn { return true }
        guard let own = picture.own, !own.signedIn else { return false }
        return picture.net == .running || picture.net.tailscaleOff
    }

    package static func boxNeedsSignIn(_ row: DeviceRow) -> Bool {
        guard row.kind == .box, !row.paused, let own = row.own, !own.signedIn else { return false }
        return row.status != .offline
    }

    package static func macCue(_ picture: DevicesPicture, signedInNow: Bool) -> OwnCue? {
        switch picture.net {
        case .off, .starting, .unavailable: return nil
        default: break
        }
        if picture.signingIn { return OwnCue("Kore's tailnet: finish signing in, it's open in your browser", .cancel) }
        if signedInNow, let own = picture.own, own.signedIn { return OwnCue(own.line, nil) }
        guard macNeedsSignIn(picture) else { return nil }
        return OwnCue(picture.own.map { $0.signedIn ? NetNodeWire.Own.signedOut(.never).line : $0.line } ?? NetNodeWire.Own.signedOut(.never).line, .signIn)
    }

    package static func boxCue(_ row: DeviceRow) -> OwnCue? {
        guard row.kind == .box, !row.paused else { return nil }
        if let step = row.ownStep { return OwnCue(step, nil) }
        guard boxNeedsSignIn(row), let own = row.own else { return nil }
        return OwnCue(own.line, row.ownPage != nil || row.koreTailnet ? .signIn : nil)
    }

    package static func macDetail(_ picture: DevicesPicture) -> String { "This Mac" }

    package static func tailnetSetting(_ picture: DevicesPicture) -> OwnCue {
        switch picture.net {
        case .off: return OwnCue("off", nil)
        case .starting: return OwnCue("starting", nil)
        case .unavailable: return OwnCue("couldn't start", nil)
        case .stopped, .signedOut, .notJoined, .running: break
        }
        if picture.signingIn { return OwnCue("finish signing in in the browser", .cancel) }
        let tailscale = picture.usingTailscale ? " · Tailscale carries the links" : ""
        if picture.net == .notJoined || picture.ownSignIn { return OwnCue("not signed in", .signIn) }
        if let own = picture.own {
            if own.signedIn { return OwnCue("signed in" + (own.login.map { " as \($0)" } ?? "") + tailscale, nil) }
            switch own.why {
            case .never?: return OwnCue("not signed in", .signIn)
            case .expired?: return OwnCue("signed out · key expired", .signIn)
            case .unreadable?, .loggedOut?, nil: return OwnCue("signed out", .signIn)
            }
        }
        return OwnCue(picture.usingTailscale ? "Tailscale carries the links" : "on", nil)
    }

    package static func macHelp(_ picture: DevicesPicture) -> String {
        [picture.tailnetName.map { "On your tailnet as \($0)" }, picture.own?.line].compactMap { $0 }.joined(separator: "\n")
    }

    package static func offline(_ row: DeviceRow, now: Date) -> String {
        switch row.status {
        case .needsAllow: return "\(row.name) hasn't allowed this Mac"
        case .stopped: return "kore-host stopped on \(row.name)"
        case .needsUpdate: return "\(row.name) needs an update"
        case .notSetUp: return "kore-host isn't set up on \(row.name)"
        default: return "\(row.name) is offline" + (row.lastSeen.map { " · last seen " + ago($0, now: now) } ?? "")
        }
    }

    package static func list(_ names: [String], cap: Int = 3) -> String {
        if names.count > cap { return names.prefix(cap).joined(separator: ", ") + " and \(names.count - cap) more" }
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }

    package static func waiting(_ row: PendingRow) -> String { "\(row.name) is waiting at \(row.at)" }

    package static func waitingDetail(_ row: PendingRow, now: Date) -> String { "at \(row.at) · " + ago(row.device.lastSeen, now: now) }
}

package struct OwnCue: Equatable, Sendable {
    package enum Action: Equatable, Sendable {
        case signIn, cancel

        package var title: String {
            switch self {
            case .signIn: "Sign in"
            case .cancel: "Cancel"
            }
        }
    }

    package var line: String
    package var action: Action?

    package init(_ line: String, _ action: Action?) {
        self.line = line
        self.action = action
    }
}

package struct NetIconLook: Equatable, Sendable {
    package enum Dot: Equatable, Sendable {
        case accent
        case ring
        case dim
    }

    package var dimmed: Bool
    package var dot: Dot?
    package var line: String

    package init(dimmed: Bool, dot: Dot?, line: String) {
        self.dimmed = dimmed
        self.dot = dot
        self.line = line
    }

    package static func of(_ picture: DevicesPicture, now: Date) -> NetIconLook {
        switch picture.net {
        case .off: return NetIconLook(dimmed: true, dot: nil, line: "KoreNet is off")
        case .starting: return NetIconLook(dimmed: true, dot: nil, line: "KoreNet is starting")
        default: break
        }
        if let first = picture.pending.first {
            let more = picture.pending.count - 1
            return NetIconLook(dimmed: false, dot: .accent, line: DevicesWords.waiting(first) + (more > 0 ? " · \(more) more" : ""))
        }
        if let until = picture.addUntil, now < until {
            if let joined = picture.joined { return NetIconLook(dimmed: false, dot: nil, line: DevicesWords.joined(joined)) }
            return NetIconLook(dimmed: false, dot: .accent, line: "Adding devices until " + until.formatted(Date.FormatStyle(date: .omitted, time: .shortened)))
        }
        switch picture.net {
        case .stopped: return NetIconLook(dimmed: true, dot: .ring, line: "Tailscale is off on this Mac")
        case .signedOut: return NetIconLook(dimmed: true, dot: .ring, line: "Tailscale is signed out on this Mac")
        case .unavailable: return NetIconLook(dimmed: true, dot: .ring, line: "Kore's tailnet couldn't start")
        case .notJoined: return NetIconLook(dimmed: true, dot: .accent, line: picture.signingIn ? DevicesWords.finishSignIn : DevicesWords.signIn)
        default: break
        }
        if picture.ownSignIn { return NetIconLook(dimmed: false, dot: .accent, line: picture.signingIn ? DevicesWords.finishSignIn : DevicesWords.signIn) }
        if DevicesWords.macNeedsSignIn(picture) {
            return NetIconLook(dimmed: false, dot: .accent, line: picture.signingIn ? DevicesWords.finishSignIn : "Kore's tailnet signed out on this Mac")
        }
        if let box = picture.devices.first(where: DevicesWords.boxNeedsSignIn) {
            return NetIconLook(dimmed: false, dot: .accent, line: "Kore's tailnet signed out on \(box.name)")
        }
        if picture.lockedOut { return NetIconLook(dimmed: false, dot: .ring, line: "This Mac waits for a Tailnet Lock signature") }
        if let expiry = picture.macKeyExpiry, expiry.timeIntervalSince(now) < 86400 {
            return NetIconLook(dimmed: false, dot: .ring, line: "This Mac's Tailscale key expires " + DevicesWords.expiresIn(expiry, now: now))
        }
        let down = picture.devices.filter(\.down)
        if down.count == 1 { return NetIconLook(dimmed: false, dot: .dim, line: DevicesWords.offline(down[0], now: now)) }
        if down.count > 1 { return NetIconLook(dimmed: false, dot: .dim, line: DevicesWords.list(down.map(\.name)) + " are offline") }
        let connected = picture.devices.filter { $0.status == .connected && !$0.paused }.map(\.name)
        if connected.isEmpty { return NetIconLook(dimmed: false, dot: nil, line: "No other devices yet") }
        return NetIconLook(dimmed: false, dot: nil, line: DevicesWords.list([picture.macName] + connected) + " connected" + (picture.usingTailscale ? " · using Tailscale" : ""))
    }
}

@MainActor @Observable
package final class NetPauses {
    package static let defaultsKey = "koreNetPaused"
    package static let shared = NetPauses(defaults: .standard, directory: { .shared })

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let directory: () -> NodeDirectory
    package private(set) var keys: Set<String>

    package init(defaults: UserDefaults, directory: @escaping () -> NodeDirectory) {
        self.defaults = defaults
        self.directory = directory
        keys = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    private func names(_ key: String) -> Set<String> {
        var all: Set<String> = [key]
        if let entry = directory().entry(forKey: key) {
            all.insert(entry.id.raw)
            if let ssh = entry.ssh { all.insert(ssh) }
        }
        return all
    }

    package func contains(_ key: String) -> Bool {
        guard !keys.isEmpty else { return false }
        return !keys.isDisjoint(with: names(key))
    }

    package func drop(_ names: Set<String>) {
        let next = keys.subtracting(names)
        guard next != keys else { return }
        keys = next
        defaults.set(next.sorted(), forKey: Self.defaultsKey)
    }

    package func set(_ key: String, paused: Bool) {
        let all = names(key)
        let next = paused ? keys.union(all) : keys.subtracting(all)
        guard next != keys else { return }
        keys = next
        defaults.set(next.sorted(), forKey: Self.defaultsKey)
    }
}
