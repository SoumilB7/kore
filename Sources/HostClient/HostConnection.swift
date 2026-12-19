import Foundation
import KoreCore
import KoreNet
import KoreTrust
import LinkProtocol
import Observation
import src

@MainActor
package protocol HostFollower: AnyObject {
    var chatId: String? { get }
    var following: ChatFollow? { get }
    func streamed(_ events: ChatEvents)
    func refused(_ message: String)
    func meta(_ meta: ChatMeta?)
    func linked(_ up: Bool)
}

@MainActor @Observable
package final class HostConnection {
    package enum Phase: Equatable, Sendable {
        case idle, connecting, online, offline
        case refused(Refused)
    }

    package enum Refused: Equatable, Sendable {
        case auth
        case version
        case replaced
        case paused
        case oldKey(String)

        package func line(_ alias: String) -> String {
            switch self {
            case .auth: "\(NodeNames.name(alias)) doesn't know this Mac"
            case .version: "\(NodeNames.name(alias)) and this Kore don't match · update one"
            case .replaced: "Another Kore here holds \(NodeNames.name(alias))"
            case .paused: "\(NodeNames.name(alias)) is taken offline on this Mac"
            case .oldKey(let line): line
            }
        }
    }

    package private(set) var alias: String
    package private(set) var grant: String
    @ObservationIgnored private var command: String
    package private(set) var phase = Phase.idle
    package private(set) var lastHeard: Date?
    package private(set) var windows: [LinkWindow] = []
    package private(set) var folders: [BoxFolder] = []
    @ObservationIgnored package private(set) var lastReason: String?
    @ObservationIgnored package private(set) var lateHello = false
    package private(set) var ghSignedIn: Bool?
    package private(set) var hostOlder = false
    @ObservationIgnored package private(set) var hostVersion: String?
    package private(set) var hostUnsigned: String?
    package private(set) var pendingDevices: [PendingDevice] = []
    @ObservationIgnored package private(set) lazy var accounts = BoxAccounts(connection: self)
    @ObservationIgnored package private(set) var chats: [String: ChatMeta] = [:]
    @ObservationIgnored package private(set) var clis: [CLIState] = []
    @ObservationIgnored package private(set) var clisHash: String?
    @ObservationIgnored package private(set) var commandLists: [String: [LinkSlash]] = [:]
    @ObservationIgnored package private(set) var boxAt: LinkMessage.Cursor?
    func forgetBoxAt() { boxAt = nil }
    @ObservationIgnored private var boxEpoch: String?
    @ObservationIgnored private var catchingUpFrom: LinkMessage.Cursor?
    @ObservationIgnored package private(set) var providers: [ProviderInfo] = []
    @ObservationIgnored package private(set) var caps: [String] = []
    @ObservationIgnored package private(set) var arsenalOff = false
    @ObservationIgnored package private(set) var arsenalSwitchRev: Int?
    @ObservationIgnored var lastMoveBytes = 0
    @ObservationIgnored package private(set) var control: LinkControlLevel?
    package func welcomed(caps: [String], control: LinkControlLevel?) {
        self.caps = caps
        self.control = control
    }
    @ObservationIgnored package private(set) var cache: HostCache
    @ObservationIgnored var loginsAsked: Set<String> = []

    @ObservationIgnored package var stableAfter: Duration = .seconds(30)
    @ObservationIgnored package var backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30), .seconds(60)]
    @ObservationIgnored var handshakeLimit: Duration = .seconds(20)

    package private(set) var route: HostRoute?
    @ObservationIgnored private var linkId: String?
    @ObservationIgnored private var linkUp: Date?
    @ObservationIgnored package private(set) var boxMinor = 0
    package static var net: (any NetRouter)?
    @ObservationIgnored package var router: (any NetRouter)?
    private var activeRouter: (any NetRouter)? { router ?? (makeTransport == nil ? Self.net : nil) }
    package var pipeDial: (@Sendable () throws -> NetTransport.Opened)? { activeRouter?.pipeDial(for: self) }
    package static var sshNet: (any NetRouter)?
    private var sshRouter: (any NetRouter)? { router ?? (makeTransport == nil ? Self.sshNet : nil) }
    @ObservationIgnored package var sleep: nonisolated(nonsending) @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    @ObservationIgnored package var probeWait: Duration = .seconds(5)
    @ObservationIgnored package private(set) var roundTrip: Duration?
    package static let roundTrips = 4
    @ObservationIgnored package var now: @Sendable () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored private var probeSentAt: ContinuousClock.Instant?
    @ObservationIgnored package var unansweredAfter: Duration = .seconds(10)
    package static var usageSink: @Sendable (ForwardedRequest) async -> Void = { await KoreUsage.shared.forwarded($0) }
    package static var planSink: @Sendable (PlanSnapshot) -> Void = { PlanSnapshotLog.shared.append($0) }
    package static var usageCatchUp: @MainActor @Sendable () async -> Void = { await HostConnection.catchUpBoxUsage() }
    @ObservationIgnored private var skipNet = false
    @ObservationIgnored private var netWhenDialable = false
    @ObservationIgnored private var netFailures = 0
    @ObservationIgnored private var nodeOnlines = 0
    @ObservationIgnored private var netDialFrom = 0
    @ObservationIgnored private var netRetry: Task<Void, Never>?
    @ObservationIgnored private var netHeldOff = false
    @ObservationIgnored private var refusedOnNet = false
    @ObservationIgnored private(set) var netUpAt: Int?
    private(set) static var netUps = 0
    @ObservationIgnored var netRetryAfter: Duration = .seconds(30)
    @ObservationIgnored private var redialNow = false
    @ObservationIgnored package private(set) var parked = false
    @ObservationIgnored package var parkedRetry: Duration = .seconds(120)
    package static let triesAtLongest = 3
    package private(set) var trying: HostRoute?
    package private(set) var tried: [String] = []
    package private(set) var gaveUp = false
    package static let giveUpDials = 16
    static let quickTriesAfterNetwork = 12
    package static let quickWait: Duration = .seconds(5)
    @ObservationIgnored private var quickTries = 0
    static let onlineWaits: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]
    @ObservationIgnored private var onlineTries: [Duration] = []
    static let freshAtMostEvery: Duration = .seconds(120)
    static let quickDialsMax = 24
    static let quickSpan: Duration = .seconds(600)
    @ObservationIgnored private var freshAt: ContinuousClock.Instant?
    @ObservationIgnored private var quickDials: [ContinuousClock.Instant] = []
    @ObservationIgnored private var failedDials = 0
    @ObservationIgnored private var wantsNet = false
    @ObservationIgnored private var switching = false
    @ObservationIgnored private var dials = 0
    @ObservationIgnored private var transportDial = 0
    @ObservationIgnored private var nodeDial: Int?
    @ObservationIgnored private var ownUp = 0
    @ObservationIgnored package private(set) var heardCount = 0
    @ObservationIgnored private var probing: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var usageWaits: [String: CheckedContinuation<UsageWire.Page?, Never>] = [:]
    @ObservationIgnored private var netSwitchWaits: [String: CheckedContinuation<NetSwitchWire.Result?, Never>] = [:]
    @ObservationIgnored private var rekeyWaits: [String: (wait: CheckedContinuation<RekeyWire.Result?, Never>, taken: @MainActor () -> Void)] = [:]
    package private(set) var keyNote: String?
    package private(set) var stateNote: String?
    package private(set) var layout: LayoutState?
    @ObservationIgnored package var onLayout: (() -> Void)?
    @ObservationIgnored private var jobWaits: [String: CheckedContinuation<JobWire.Result?, Never>] = [:]
    @ObservationIgnored private var usageCursor: Int?
    @ObservationIgnored private var usagePull: Task<Void, Never>?
    @ObservationIgnored private var cacheHeld = false
    @ObservationIgnored private var heldWrites = false
    @ObservationIgnored package private(set) var probes = 0
    @ObservationIgnored private var bulkAt: ContinuousClock.Instant?
    @ObservationIgnored private var bulkAsks = 0
    @ObservationIgnored private var probeWhy = ""
    @ObservationIgnored package var bulkAlive: Duration = .seconds(20)
    static let bulkAsksMax = 2
    static let patientProbes: Set<String> = ["network"]
    static let patientAsksMax = 2
    static let patientAsksShown = 1

    package func bulkMoved() { bulkAt = now() }
    @ObservationIgnored private var shownBy: Set<String> = []
    @ObservationIgnored private var looker: Task<Void, Never>?
    @ObservationIgnored package var onScreenCheck: Duration = .seconds(15)
    @ObservationIgnored private var talked = 0
    @ObservationIgnored private var probeAsked: String?
    @ObservationIgnored package var onScreenWait: Duration = .seconds(2)
    @ObservationIgnored private var netDead = false
    // Tailscale's control server reports a node online seconds late; dial every known node regardless.
    static let restartDials: [Duration] = [.zero, .seconds(1), .seconds(2), .seconds(5)]
    @ObservationIgnored private var restartWaits: [Duration] = []
    @ObservationIgnored private var everyNodeNext = false
    @ObservationIgnored private(set) var everyNode = false

    @ObservationIgnored package let linkBytes = LinkBytes()
    @ObservationIgnored private var lane = LinkZipLane()
    @ObservationIgnored var takesDeflate = true

    @ObservationIgnored private var reads: [String: Data] = [:]
    private func ask(_ id: String, _ payload: Data) {
        reads[id] = payload
        put(payload)
    }

    private func put(_ payload: Data, urgent: Bool = false) {
        guard let transport else { return }
        lane.send(payload, urgent: urgent) { transport.send($0, urgent: urgent) }
    }

    @ObservationIgnored private let makeTransport: (@MainActor () -> any HostTransport)?
    @ObservationIgnored private var transport: (any HostTransport)?
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var pinger: Task<Void, Never>?
    @ObservationIgnored private var redial: Task<Void, Never>?
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var users = 0
    @ObservationIgnored private var holds: [Hold: Int] = [:]
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var heard = false
    @ObservationIgnored private var heardAt: Date?
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private let tag = String(UUID().uuidString.prefix(8)).lowercased()
    @ObservationIgnored private var resend: [String: Data] = [:]
    @ObservationIgnored private var kept: [String: (at: Date, chatId: String)] = [:]
    @ObservationIgnored private var expired: [String: Int] = [:]
    @ObservationIgnored private var outbox: [(id: String, payload: Data)] = []
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var waiting: [String: CheckedContinuation<LinkMessage.Result, Never>] = [:]
    @ObservationIgnored private var folderAsks: [String: CheckedContinuation<[BoxFolder], Never>] = [:]
    @ObservationIgnored private var historyAsks: [String: CheckedContinuation<[HistorySession], Never>] = [:]
    @ObservationIgnored private var followers: [String: Weak] = [:]
    @ObservationIgnored private var wantRaw: Set<String> = []
    @ObservationIgnored private var calls: Set<String> = []
    @ObservationIgnored private var answers: [String: ChatCallResult] = [:]
    @ObservationIgnored private var uploadWaits: [String: CheckedContinuation<LinkMessage.Result, Never>] = [:]
    @ObservationIgnored private var pieceWaits: [String: CheckedContinuation<(offset: Int, total: Int, data: String)?, Never>] = [:]
    @ObservationIgnored private var raws: [String: Data] = [:]
    @ObservationIgnored private var early: [String: LinkMessage.Result] = [:]
    @ObservationIgnored private var saveQueued = false
    @ObservationIgnored private var snapshotWatchers: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var linkWatchers: [String: @MainActor (Bool) -> Void] = [:]
    @ObservationIgnored private var metaWatchers: [String: @MainActor ([String]) -> Void] = [:]
    @ObservationIgnored private var tabWatchers: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var attentionWatchers: [String: @MainActor (_ chatId: String, _ ended: AttnTurn?) -> Void] = [:]
    package private(set) var attention = BoxAttention()
    @ObservationIgnored private var unacked: [String: Int] = [:]
    @ObservationIgnored private var acking: [String: Int] = [:]
    @ObservationIgnored var fileWatchers: [String: (folders: Set<String>, changed: (@MainActor (BoxChange) -> Void)?)] = [:]
    @ObservationIgnored var fileCopies: [String: BoxCopyRun] = [:]
    @ObservationIgnored var fileUsages: [String: BoxUsageRun] = [:]
    @ObservationIgnored var fileHits: [String: @MainActor ([FileHit]) -> Void] = [:]
    @ObservationIgnored private var syncReaders: [String: @MainActor (Data) -> Void] = [:]
    @ObservationIgnored var boxReaders: [String: @MainActor (Data) -> Void] = [:]
    @ObservationIgnored private var shownTabs: [String: String] = [:]

    private struct Weak {
        weak var follower: (any HostFollower)?
    }

    package static let defaultGrant = "laptop"

    package init(
        alias: String, grant: String = defaultGrant, command: String = SSHTransport.defaultCommand, cache: HostCache? = nil,
        transport: (@MainActor () -> any HostTransport)? = nil
    ) {
        self.alias = alias
        self.grant = grant
        self.command = command
        self.cache = cache ?? HostCache(alias: alias)
        makeTransport = transport
        if let state = self.cache.state() {
            windows = state.windows
            chats = Dictionary(state.chats.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
            for meta in state.chats { if let hash = meta.commandsHash, let commands = meta.commands { commandLists[hash] = commands } }
            clis = state.clis
            providers = state.providers
            folders = state.folders
            lastHeard = state.updated.map(Date.init(timeIntervalSince1970:))
            heardAt = lastHeard
            usageCursor = state.usageCursor
            attention = BoxAttention(heardAt: state.attnAt)
        }
        let now = HostCache.now()
        for pending in self.cache.outbox() {
            guard let at = pending.at, now.timeIntervalSince(at) < HostCache.sendLifetime else {
                if let chat = pending.chatId { expired[chat, default: 0] += 1 }
                HostLog.note(alias, "send expired", pending.id)
                continue
            }
            outbox.append((pending.id, pending.payload))
            resend[pending.id] = pending.payload
            if let chat = pending.chatId { kept[pending.id] = (at, chat) }
        }
        if !expired.isEmpty { keepOutbox() }
    }

    static var open: [String: HostConnection] {
        get { HeldLinks.shared.open }
        set { HeldLinks.shared.open = newValue }
    }
    private static var made: [String: HostConnection] = [:]

    package static func existing(_ alias: String) -> HostConnection? { open[alias] }

    package static func named(_ alias: String, grant: String? = nil, command: String? = nil) -> HostConnection {
        let alias = current(alias)
        if let connection = open[alias] ?? made[alias] {
            if let grant, grant != connection.grant { connection.grant = grant }
            if let command, command != connection.command { connection.command = command }
            return connection
        }
        let connection = HostConnection(alias: alias, grant: grant ?? defaultGrant, command: command ?? SSHTransport.defaultCommand)
        open[alias] = connection
        made[alias] = connection
        return connection
    }

    package static func forget(_ key: String) {
        var seen = Set<ObjectIdentifier>()
        for connection in [open[key], made[key]].compactMap({ $0 }) where seen.insert(ObjectIdentifier(connection)).inserted {
            connection.forgotten = true
            connection.stop()
            connection.pendingDevices = []
        }
        open[key] = nil
        made[key] = nil
    }

    @ObservationIgnored package private(set) var forgotten = false

    package static func current(_ key: String) -> String {
        guard !NodeDirectory.isNodeKey(key), made[key] == nil else { return key }
        return NodeDirectory.shared.all.values.first { $0.ssh == key && $0.rekeyed }?.id.raw ?? key
    }

    package static func quitAll() {
        for connection in open.values { connection.quit() }
    }

    func quit() {
        guard ready, let transport else { return }
        lane.flush()
        transport.send(HostWire.bye())
        transport.drain(timeout: 0.5)
    }

    package static func live(_ alias: String) -> HostConnection? { open[alias] }

    package static func adopt(_ connection: HostConnection) {
        open[connection.alias] = connection
        made[connection.alias] = connection
    }

    package enum Hold: Sendable {
        case window
        case need
        case keep
    }

    package var wanted: Bool { (holds[.window] ?? 0) + (holds[.need] ?? 0) > 0 }
    package var windowOpen: Bool { (holds[.window] ?? 0) > 0 }
    package private(set) var waitsForNeed = false
    package static var windowOpened: (@MainActor (HostConnection) -> Void)?

    package func retain(_ hold: Hold = .need) {
        if !forgotten, Self.open[alias] == nil { Self.open[alias] = self }
        users += 1
        holds[hold, default: 0] += 1
        if users == 1 { activeRouter?.using(self, true) }
        if hold == .window { Self.windowOpened?(self) }
        if users == 1 {
            waitsForNeed = false
            dial()
        } else if hold != .keep {
            dialNow()
        }
    }

    package func release(_ hold: Hold = .need) {
        users = max(0, users - 1)
        holds[hold] = max(0, (holds[hold] ?? 0) - 1)
        guard users == 0 else {
            if !wanted, transport == nil, !waitsForNeed, redial != nil || parked { waitForNeed() }
            return
        }
        stop()
        activeRouter?.using(self, false)
        if Self.open[alias] === self { Self.open[alias] = nil }
    }

    package func need() {
        guard users > 0, waitsForNeed else { return }
        dialNow()
    }

    private func dialNow() {
        guard users > 0, transport == nil, !forgotten, redial != nil || parked || waitsForNeed else { return }
        redial?.cancel()
        redial = nil
        attempts = 0
        failedDials = 0
        if waitsForNeed, case .offline = phase { phase = .connecting }
        waitsForNeed = false
        dial()
    }

    private func waitForNeed() {
        redial?.cancel()
        redial = nil
        restartWaits = []
        parked = false
        if trying != nil { trying = nil }
        guard !waitsForNeed else { return }
        waitsForNeed = true
        HostLog.note(alias, "waiting", "no window · dials when opened or needed")
    }

    package var inUse: Bool { users > 0 }

    package static var held: [HostConnection] { Array(open.values) }

    package var sshCommand: String { command }

    package var sshAlias: String { NodeDirectory.shared.sshAlias(forKey: alias) ?? alias }

    package var name: String { NodeNames.name(alias) }

    package var isOnline: Bool { phase == .online && ready }
    var lostLine: String { "Lost \(NodeNames.name(alias)) before it answered" }
    package var dialing: Bool { transport != nil && !ready }

    package var netPeer: NetPeer? { (transport as? NetTransport)?.peer }
    package var dialNumber: Int { transportDial }
    var nodeHeardOnLink: Bool { transport != nil && nodeDial == transportDial }

    package static var devicesCatchUp: (@MainActor (HostConnection) -> Void)?
    package static var devicesResult: (@MainActor (HostConnection, DevicesWire.Result) -> Void)?
    package static var serviceAsked: (@MainActor (HostConnection, ServiceWire.Ask) -> Void)?
    package static var serviceAskOver: (@MainActor (HostConnection, String) -> Void)?

    package var boxDevice: UUID? { netPeer?.record.id ?? NodeDirectory.shared.entry(forKey: alias)?.device }

    package func serviceAnswer(_ answer: ServiceWire.Answer) { put(BoxTools.encode(answer)) }

    package func retry() {
        guard users > 0, transport == nil else { return }
        redial?.cancel()
        attempts = 0
        dial()
    }

    func onSnapshot(_ key: String, _ action: (@MainActor () -> Void)?) { snapshotWatchers[key] = action }

    package func onLink(_ key: String, _ action: (@MainActor (Bool) -> Void)?) { linkWatchers[key] = action }

    package func onChatMeta(_ key: String, _ action: (@MainActor ([String]) -> Void)?) { metaWatchers[key] = action }

    package func onTabs(_ key: String, _ action: (@MainActor () -> Void)?) { tabWatchers[key] = action }

    package func onAttention(_ key: String, _ action: (@MainActor (_ chatId: String, _ ended: AttnTurn?) -> Void)?) {
        attentionWatchers[key] = action
    }

    private func attentionChanged(_ chatId: String, _ ended: AttnTurn?) {
        for watcher in attentionWatchers.values { watcher(chatId, ended) }
    }

    package func sawAttention(_ chatId: String) {
        guard let seen = unacked[chatId], acking[chatId] != seen, isOnline, caps.contains(LayoutExport.authorityCap) else { return }
        acking[chatId] = seen
        Task { @MainActor [weak self] in
            guard let result = await self?.command({ HostWire.command(id: $0, .control(.attnAck, ControlArgs(chatId: chatId, seen: seen))) }) else { return }
            if self?.acking[chatId] == seen { self?.acking[chatId] = nil }
            if result.ok, self?.unacked[chatId] == seen { self?.unacked[chatId] = nil }
        }
    }

    func onSync(_ folder: String, _ read: (@MainActor (Data) -> Void)?) { syncReaders[folder] = read }

    package func follow(_ follower: any HostFollower) {
        guard let id = follower.chatId else { return }
        followers[id] = Weak(follower: follower)
        attention.seen(id)
        if let count = expired.removeValue(forKey: id) {
            follower.refused(count == 1 ? "A message from before Kore quit waited over a day and wasn't sent" : "\(count) messages from before Kore quit waited over a day and weren't sent")
        }
        if ready { askEvents(follower) }
    }

    package func isFollowed(_ chatId: String) -> Bool { followers[chatId]?.follower != nil }

    package func unfollow(_ follower: any HostFollower) {
        guard let id = follower.chatId, followers[id]?.follower === follower else { return }
        followers[id] = nil
        if ready, streams { put(StreamWire.encode(ChatUnfollow(chatId: id))) }
    }

    package var streams: Bool { caps.contains("stream") }

    @discardableResult
    package func post(_ payload: Data) -> Bool {
        guard ready, transport != nil else { return false }
        put(payload)
        return true
    }

    private func askEvents(_ follower: any HostFollower) {
        guard streams else {
            return follower.refused(control == .full ? "\(NodeNames.name(alias)) needs an update to open its chats" : "\(NodeNames.name(alias)) lets this Mac only watch: set it up again")
        }
        if let ask = follower.following { put(StreamWire.encode(ask)) }
    }

    package func command(_ payload: (String) -> Data, urgent: Bool = false) async -> LinkMessage.Result {
        await command(payload, resending: false, urgent: urgent)
    }

    private var urgentIds: Set<String> = []
    private var sentNow: [String: Data] = [:]
    private var askAgain: [String] = []
    private var askedAgain: Set<String> = []

    private func command(_ payload: (String) -> Data, resending: Bool, keeping chatId: String? = nil, urgent: Bool = false) async -> LinkMessage.Result {
        serial += 1
        let id = "c\(serial).\(tag)"
        let data = payload(id)
        if urgent { urgentIds.insert(id) }
        sentNow[id] = data
        defer {
            urgentIds.remove(id)
            sentNow[id] = nil
            askedAgain.remove(id)
        }
        if case .refused(let why) = phase { return LinkMessage.Result(id: id, ok: false, code: .unknown, message: why.line(name)) }
        if resending {
            resend[id] = data
            if let chatId { kept[id] = (Date(), chatId) }
            keepOutbox()
        }
        defer { answered(id) }
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            if ready, transport != nil {
                inFlight.insert(id)
                put(data, urgent: urgent)
                armWatchdog()
            } else {
                outbox.append((id, data))
                need()
            }
        }
    }

    func commandRaw(_ payload: (String) -> Data, resend: Bool = false) async -> (LinkMessage.Result, Data?) {
        await commandRaw(payload, resending: resend)
    }

    private func commandRaw(_ payload: (String) -> Data, resending: Bool) async -> (LinkMessage.Result, Data?) {
        var asked = ""
        let result = await command({ id in
            asked = id
            wantRaw.insert(id)
            return payload(id)
        }, resending: resending)
        wantRaw.remove(asked)
        return (result, raws.removeValue(forKey: result.id))
    }

    package func call(_ chatId: String, _ command: ChatCommand, arsenal: String? = nil, arsenalUntil: Int64? = nil, note: String? = nil, urgent: Bool = false) async -> ChatCallResult {
        var asked = ""
        let result = await self.command({ id in
            asked = id
            calls.insert(id)
            return StreamWire.encode(ChatCall(id: id, chatId: chatId, command: command, arsenal: arsenal, arsenalUntil: arsenalUntil, note: note))
        }, resending: true, keeping: command.keptUntilTaken ? chatId : nil, urgent: urgent)
        calls.remove(asked)
        return answers.removeValue(forKey: result.id) ?? ChatCallResult(id: result.id, ok: result.ok, code: result.code, message: result.message)
    }

    package func upload(_ data: Data, name: String, mime: String) async -> Result<String, HostRefusal> {
        guard ready, transport != nil else { return .failure(HostRefusal(message: "\(NodeNames.name(alias)) can't be reached")) }
        serial += 1
        let uploadId = "u\(serial).\(tag)"
        put(HostWire.encode(.blobPutBegin(uploadId: uploadId, name: name, mime: mime, size: data.count, sha256: HostWire.sha256(data))))
        var index = 0
        var offset = 0
        while offset < data.count {
            let piece = data[offset..<min(offset + LinkUploads.chunkMax, data.count)]
            put(HostWire.encode(.blobPutChunk(uploadId: uploadId, index: index, data: piece.base64EncodedString())))
            index += 1
            offset += piece.count
        }
        put(HostWire.encode(.blobPutEnd(uploadId: uploadId)))
        let result = await withCheckedContinuation { uploadWaits["blob.put:" + uploadId] = $0 }
        guard result.ok, let blob = result.blobId else { return .failure(HostRefusal(result, alias: alias)) }
        return .success(blob)
    }

    package func download(chatId: String, ref: String, most: Int) async -> Data? {
        var data = Data()
        var total: Int?
        while total.map({ data.count < $0 }) ?? true {
            guard ready, transport != nil else { return nil }
            serial += 1
            let id = "g\(serial).\(tag)"
            ask(id, HostWire.encode(.blobGet(id: id, chatId: chatId, ref: ref, variant: .full, offset: data.count)))
            guard let piece = await withCheckedContinuation({ pieceWaits[id] = $0 }), piece.offset == data.count, piece.total <= most,
                let bytes = Data(base64Encoded: piece.data), !bytes.isEmpty || piece.total == data.count
            else { return nil }
            total = piece.total
            data.append(bytes)
            if bytes.isEmpty { break }
        }
        return data.count == total ? data : nil
    }

    package func later(_ id: String) async -> LinkMessage.Result {
        if let result = early.removeValue(forKey: id) { return result }
        return await withCheckedContinuation { waiting[id] = $0 }
    }

    package func addFolder(_ typed: String) async -> Result<BoxFolder, HostRefusal> {
        let path = absolute(typed.trimmingCharacters(in: .whitespacesAndNewlines))
        let (result, raw) = await commandRaw { HostWire.addFolder(id: $0, path: path) }
        guard result.ok, let list = HostWire.folders(raw) else {
            return .failure(HostRefusal(message: result.code == .goneFolder ? "Not found on \(NodeNames.name(alias))" : result.message ?? "\(NodeNames.name(alias)) refused it"))
        }
        folders = list
        saveSoon()
        let wanted = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let folder = list.first(where: { $0.path == wanted }) ?? list.last else { return .failure(HostRefusal(message: "Not found on \(NodeNames.name(alias))")) }
        return .success(folder)
    }

    package func setFolderTrust(_ path: String, trusted: Bool) async {
        _ = await command { HostWire.folderTrust(id: $0, path: path, trusted: trusted) }
    }

    package func absolute(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        for folder in folders {
            guard let window = windows.first(where: { $0.id == folder.windowId }), window.path.hasPrefix("~"),
                folder.path.hasSuffix(String(window.path.dropFirst()))
            else { continue }
            let home = String(folder.path.dropLast(window.path.count - 1))
            return home + path.dropFirst()
        }
        return path
    }

    package func listFolders() async -> [BoxFolder] {
        guard ready, transport != nil else { return folders }
        serial += 1
        let id = "f\(serial)"
        ask(id, HostWire.foldersList(id: id))
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            self?.answerFolders(id, nil)
        }
        let listed = await withCheckedContinuation { folderAsks[id] = $0 }
        timeout.cancel()
        return listed
    }

    package func closedChats(windowId: String, archived: Bool = false) async -> [HistorySession] {
        guard ready, transport != nil else { return [] }
        serial += 1
        let id = "h\(serial).\(tag)"
        ask(id, HostWire.encode(.historyList(id: id, windowId: windowId, query: nil, archived: archived, offset: 0)))
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            self?.historyAsks.removeValue(forKey: id)?.resume(returning: [])
        }
        let listed = await withCheckedContinuation { historyAsks[id] = $0 }
        timeout.cancel()
        return listed
    }

    package var marksLive: Bool { caps.contains("live") }

    package var keepsHistory: Bool { caps.contains("history") }

    package func history(_ kind: ControlKind, _ args: ControlArgs) async -> Result<LinkMessage.Result, HostRefusal> {
        let result = await command { HostWire.command(id: $0, .control(kind, args)) }
        return result.ok ? .success(result) : .failure(HostRefusal(result, alias: alias))
    }

    package func reopen(_ chatId: String) async -> Result<String, HostRefusal> {
        let result = await command { HostWire.command(id: $0, .control(.tabReopen, ControlArgs(sourceId: chatId))) }
        guard result.ok, let id = result.chatId else { return .failure(HostRefusal(result, alias: alias)) }
        return .success(id)
    }

    private func answerFolders(_ id: String, _ list: [BoxFolder]?) {
        guard let ask = folderAsks.removeValue(forKey: id) else { return }
        if let list {
            folders = list
            saveSoon()
        }
        ask.resume(returning: list ?? folders)
    }

    private func dial(quietly: Bool = false) {
        guard users > 0, transport == nil, !forgotten else { return }
        redial = nil
        parked = false
        waitsForNeed = false
        if isPaused(alias) { return refuse(.paused) }
        if phase != .offline { phase = .connecting }
        let useNet = !skipNet
        skipNet = false
        everyNode = useNet && everyNodeNext
        everyNodeNext = false
        let transport: any HostTransport
        if useNet, let net = activeRouter?.transport(for: self) {
            transport = net
            route = .net
            netDialFrom = nodeOnlines
        } else if makeTransport == nil, NodeDirectory.isNodeKey(alias), NodeDirectory.shared.sshAlias(forKey: alias) == nil {
            transport = ClosedTransport("no SSH route: \(name) is reached over KoreNet only")
            route = .ssh(alias: sshAlias, grant: grant)
        } else {
            transport = sshRouter?.sshTransport(for: self) ?? makeTransport?() ?? SSHTransport(alias: alias, grant: grant, command: command)
            route = .ssh(alias: sshAlias, grant: grant)
        }
        if !ready, phase != .online, !quietly {
            let word = route == .net ? "net" : "ssh"
            if trying != route { trying = route }
            if tried.last != word, !tried.contains(word) { tried.append(word) }
            if gaveUp { gaveUp = false }
        }
        dials += 1
        transportDial = dials
        self.transport = transport
        lane = LinkZipLane(bytes: linkBytes)
        ready = false
        do {
            try transport.start()
        } catch {
            self.transport = nil
            dropped("couldn't start: \(error.localizedDescription)")
            return
        }
        pump = Task { [weak self] in
            for await event in transport.events {
                guard let self else { return }
                if self.transport === transport {
                    switch event {
                    case .frame(let data): self.take(data)
                    case .closed(let reason): self.dropped(reason)
                    }
                } else if let retiring = self.retiring, retiring.transport === transport {
                    self.retiringTook(event, retiring)
                } else {
                    return
                }
            }
        }
        let limit = handshakeLimit
        let sleep = sleep
        pinger = Task { [weak self] in
            await sleep(limit)
            guard let self, !Task.isCancelled, self.transport === transport, !self.ready else { return }
            self.drop("no answer")
        }
    }

    private func drop(_ reason: String) {
        transport?.close()
        if transport != nil { dropped(reason) }
    }

    private func stop() {
        redial?.cancel()
        redial = nil
        paceAgain?.cancel()
        paceAgain = nil
        waitsForNeed = false
        clearNetHold()
        restartWaits = []
        netDead = false
        endSideLinks()
        let transport = transport
        if ready {
            lane.flush()
            transport?.send(HostWire.bye())
        }
        if linkUp != nil { endLink("stopped") }
        teardown()
        transport?.close()
        phase = .idle
        for (id, _) in outbox { finish(id, ok: false, message: "\(NodeNames.name(alias)) closed") }
        outbox = []
        for id in Array(waiting.keys) { finish(id, ok: false, message: "\(NodeNames.name(alias)) closed") }
        endUploads("\(NodeNames.name(alias)) closed")
    }

    private func endUploads(_ why: String) {
        for (id, wait) in uploadWaits { wait.resume(returning: LinkMessage.Result(id: id, ok: false, code: .unknown, message: why)) }
        uploadWaits = [:]
        for wait in pieceWaits.values { wait.resume(returning: nil) }
        pieceWaits = [:]
    }

    private func teardown() {
        if route == .net { SSHTailnetRoute.linked(sshAlias, node: nil) }
        pump?.cancel()
        pinger?.cancel()
        probing?.cancel()
        watchdog?.cancel()
        looker?.cancel()
        looker = nil
        pump = nil
        pinger = nil
        probing = nil
        watchdog = nil
        transport = nil
        route = nil
        for (_, wait) in usageWaits { wait.resume(returning: nil) }
        usageWaits = [:]
        for (_, wait) in netSwitchWaits { wait.resume(returning: nil) }
        netSwitchWaits = [:]
        for (_, rekey) in rekeyWaits { rekey.wait.resume(returning: nil) }
        rekeyWaits = [:]
        for (_, wait) in jobWaits { wait.resume(returning: nil) }
        jobWaits = [:]
        let was = ready
        ready = false
        if was { for follower in liveFollowers { follower.linked(false) } }
        for id in Array(folderAsks.keys) { answerFolders(id, nil) }
        for (_, ask) in historyAsks { ask.resume(returning: []) }
        historyAsks = [:]
        reads = [:]
    }

    private func endLink(_ reason: String?) {
        HostLog.linkEnded(alias, id: linkId, route: route, up: linkUp, reason: reason)
        (linkId, linkUp) = (nil, nil)
    }

    private func dropped(_ reason: String?) {
        guard transport != nil || pump != nil else { return }
        if ready, !switching { droppedAt = now() }
        paceSaid = nil
        let forgot: Bool
        if reason == "bye unknown", case .ssh? = route, let router = sshRouter { forgot = router.forgotten(self) } else { forgot = false }
        let oldKey = reason == "bye unknown" && route == .net ? sshRouter?.oldKeyOnNet(self) : nil
        if reason == "bye unknown", route == .net, oldKey == nil, !refusedOnNet {
            refusedOnNet = true
            HostLog.note(alias, "korenet", "refused this Mac's key · staying on SSH to re-key")
        }
        let quietNet = netDead && route == .net
        netDead = false
        let moved = quietNet && activeRouter?.otherNodeOnline(self) == true
        let dead = quietNet && !moved
        let restarting = route == .net && !restartWaits.isEmpty && !ready
        let nodeCame = route == .net && !ready && nodeOnlines > netDialFrom && takeQuickDial()
        if nodeCame { HostLog.note(alias, "korenet", "a node came online meanwhile · dialling KoreNet again") }
        let netFailed = route == .net && (!ready || dead) && !redialNow && !switching && !restarting && !nodeCame
        let now = redialNow || netFailed || switching || moved || nodeCame
        if moved { everyNodeNext = true }
        let quiet = switching
        redialNow = false
        switching = false
        if netFailed { skipNet = true }
        if netFailed, netFailures >= 1 || dead { holdNet(netFailures) }
        if netFailed { netFailures += 1 }
        endSideLinks()
        endLink(reason)
        teardown()
        for id in inFlight.sorted(by: HostCache.sendOrder) {
            if let data = resend[id] { outbox.append((id, data)) } else { finish(id, ok: false, message: lostLine) }
        }
        inFlight = []
        endUploads("Lost \(NodeNames.name(alias))")
        for id in waiting.keys where id.hasSuffix(HostWire.doneSuffix) { finish(id, ok: false, message: lostLine) }
        if case .refused = phase { return }
        if let oldKey {
            phase = .refused(.oldKey(oldKey))
            lastReason = reason
            HostLog.note(alias, "refused", oldKey)
            for watcher in Array(linkWatchers.values) { watcher(false) }
            return
        }
        if forgot {
            phase = .refused(.auth)
            lastReason = reason
            HostLog.note(alias, "refused", Refused.auth.line(alias))
            for watcher in Array(linkWatchers.values) { watcher(false) }
            return
        }
        if quiet {
            phase = .connecting
        } else {
            if phase == .online || lastHeard == nil { lastHeard = heardAt ?? lastHeard }
            phase = .offline
            lastReason = reason
            for watcher in Array(linkWatchers.values) { watcher(false) }
        }
        if !quiet, !restarting, restartWaits.isEmpty { failedDials += 1 }
        guard users > 0 else { return }
        if !wanted, !now || failedDials >= Self.giveUpDials { return waitForNeed() }
        if !restartWaits.isEmpty, !skipNet {
            let wait = restartWaits.removeFirst()
            if wait == .zero {
                everyNodeNext = true
                return dial()
            }
            let sleep = sleep
            redial = Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled, let self else { return }
                self.everyNodeNext = true
                self.dial()
            }
            return
        }
        if now, failedDials < Self.giveUpDials { return dial() }
        if let wait = onlineTries.first, takeQuickDial() {
            onlineTries.removeFirst()
            let sleep = sleep
            redial = Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled else { return }
                self?.dial()
            }
            return
        }
        if quickTries > 0, takeQuickDial() {
            quickTries -= 1
            let wait = min(backoff[min(attempts, backoff.count - 1)], Self.quickWait)
            attempts += 1
            let sleep = sleep
            redial = Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled else { return }
                self?.dial()
            }
            return
        }
        if attempts >= backoff.count - 1 + Self.triesAtLongest || failedDials >= Self.giveUpDials {
            parked = true
            failedDials = 0
            if trying != nil { trying = nil }
            if !gaveUp { gaveUp = true }
            HostLog.note(alias, "waiting", "for a wake, a network change or the box online · tried again in \(parkedRetry.components.seconds) s")
            let (sleep, wait) = (sleep, parkedRetry)
            redial = Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled else { return }
                self?.dial(quietly: true)
            }
            return
        }
        let wait = backoff[min(attempts, backoff.count - 1)]
        attempts += 1
        let sleep = sleep
        redial = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled else { return }
            self?.dial()
        }
    }

    private func take(_ frame: Data) {
        guard let data = try? LinkZip.unpack(frame, max: LinkFrame.outboundMax) else { return drop("a frame Kore couldn't read") }
        linkBytes.received(data, wire: frame.count)
        heard = true
        heardAt = Date()
        heardCount += 1
        if let probing {
            probing.cancel()
            self.probing = nil
        }
        bulkAsks = 0
        let inbound: HostInbound
        do {
            inbound = try HostWire.decode(data)
        } catch {
            talked += 1
            HostLog.note(alias, "unreadable frame", nil)
            return
        }
        if case .folders(let id, _) = inbound, id == probeAsked {
            if let at = probeSentAt { tookRoundTrip(now() - at) }
            probeSentAt = nil
        } else {
            talked += 1
        }
        switch inbound {
        case .events(let events):
            followers[events.chatId]?.follower?.streamed(events)
        case .box(let type, let data):
            if let key = BoxStreams.key(type, data) { boxReaders[key]?(data) }
        case .folders(let id, let list):
            if folderAsks[id] != nil {
                answerFolders(id, list)
            } else if let message = try? LinkMessage.decode(data) {
                handle(message, raw: data)
            }
        case .link(let message):
            handle(message, raw: data)
        }
    }

    func listsForHello() -> [String] {
        let named = Set(chats.values.compactMap(\.commandsHash))
        commandLists = commandLists.filter { named.contains($0.key) }
        return commandLists.keys.sorted()
    }

    private func resolved(_ meta: ChatMeta) -> ChatMeta {
        guard let hash = meta.commandsHash else { return meta }
        var meta = meta
        if let commands = meta.commands {
            commandLists[hash] = commands
        } else if let kept = commandLists[hash] {
            meta.commands = kept
        } else {
            HostLog.note(alias, "link", "a chat's / list isn't here (\(hash))")
        }
        return meta
    }

    private func handle(_ message: LinkMessage, raw: Data) {
        switch message {
        case .challenge:
            put(HostWire.hello(build: HostLog.build, clisHash: clisHash, commandLists: listsForHello(), deflate: takesDeflate, at: boxAt))
        case .welcome(let welcome):
            boxEpoch = welcome.epoch
            hostOlder = HostWire.older(welcome)
            hostVersion = welcome.host.koreVersion
            hostUnsigned = welcome.host.unsignedBy
            boxMinor = welcome.proto.major == LinkProto.major ? welcome.proto.minor : 0
            providers = welcome.providers
            caps = welcome.caps
            control = welcome.policy.control
            if takesDeflate, welcome.caps.contains(LinkZip.cap), !lane.on {
                put(LinkZip.capsMessage)
                lane.on = true
            }
        case .bye(let reason):
            switch reason {
            case .auth: refuse(.auth)
            case .version: refuse(.version)
            case .replaced where transportDial < ownUp:
                redialNow = true
                drop("\(NodeNames.name(alias)) took this Mac's newer link")
            case .replaced: refuse(.replaced)
            case .rekeyed:
                redialNow = true
                drop("\(NodeNames.name(alias)) took this Mac's new key")
            case .slow:
                lateHello = true
                drop("\(NodeNames.name(alias)) waited too long for this Mac")
            case .restart:
                attempts = 0
                if route == .net {
                    var at = Duration.zero
                    restartWaits = Self.restartDials.map { mark in
                        defer { at = mark }
                        return mark - at
                    }
                }
                netFailures = 0
                drop("\(NodeNames.name(alias)) is restarting")
            case .unreadable: drop("\(NodeNames.name(alias)) can't read its device list")
            default: drop("\(NodeNames.name(alias)) said \(reason.rawValue)")
            }
        case .snapshot(let rev, let windows, let chats, let extras):
            applied(rev)
            self.windows = windows
            let old = self.chats
            self.chats = Dictionary(chats.map { ($0.id, resolved($0)) }, uniquingKeysWith: { _, b in b })
            if let clis = extras?.clis {
                self.clis = clis
                clisHash = extras?.clisHash
            }
            arsenalOff = extras?.arsenalOff == true
            arsenalSwitchRev = extras?.arsenalSwitchRev
            stateNote = extras?.stateNote
            layout = extras?.layout
            linkedUp(changed: Set(self.chats.keys).union(old.keys))
            onLayout?()
        case .delta(let rev, let windows, let chats, let removed, let extras, let since):
            if let since, since != (catchingUpFrom ?? boxAt)?.rev {
                boxAt = nil
                return drop("\(NodeNames.name(alias)) caught up from a revision this Mac doesn't hold")
            }
            applied(rev)
            if let windows { self.windows = windows }
            if let state = extras?.layout, state != layout { layout = state }
            if extras?.clis != nil { clisHash = extras?.clisHash }
            if let rev = extras?.arsenalSwitchRev {
                arsenalSwitchRev = rev
                arsenalOff = extras?.arsenalOff == true
                stateNote = extras?.stateNote
            }
            if let clis = extras?.clis, clis != self.clis {
                self.clis = clis
                for (id, entry) in followers where chats?.contains(where: { $0.id == id }) != true {
                    entry.follower?.meta(self.chats[id])
                }
            }
            for chat in chats ?? [] {
                let chat = resolved(chat)
                self.chats[chat.id] = chat
                followers[chat.id]?.follower?.meta(chat)
            }
            for id in removed ?? [] {
                self.chats[id] = nil
                followers[id]?.follower?.meta(nil)
                attention.gone(id)
            }
            if let chats, !chats.isEmpty { for watcher in metaWatchers.values { watcher(chats.map(\.id)) } }
            if chats?.isEmpty == false, BoxUpdates.shared.latest != nil, let box = BoxUpdates.Box(self), !box.working {
                BoxUpdates.shared.consider(box)
            }
            if windows != nil || chats?.isEmpty == false { for watcher in tabWatchers.values { watcher() } }
            if windows != nil || extras?.layout != nil { onLayout?() }
            if since != nil { return linkedUp(changed: []) }
            saveSoon()
        case .attnState(let aid, let open, let recent):
            for turn in recent { unacked[turn.chatId] = aid }
            let before = Set(attention.openChats)
            let news = attention.state(open: open, recent: recent, followed: isFollowed)
            let ended = Dictionary(news.map { ($0.chatId, $0) }, uniquingKeysWith: { _, b in b })
            for id in before.union(attention.openChats).union(ended.keys).sorted() { attentionChanged(id, ended[id]) }
            saveSoon()
        case .attnEvent(let aid, let op, let item, let key, let turn):
            if op == .turn, let turn { unacked[turn.chatId] = aid }
            let chatId = item?.chatId ?? turn?.chatId ?? key.map { key in String(key.prefix { $0 != "/" }) }
            let news = attention.event(op, item: item, key: key, turn: turn, followed: isFollowed)
            if let chatId { attentionChanged(chatId, news) }
            if turn != nil { saveSoon() }
        case .historyPage(let id, _, let sessions, _):
            historyAsks.removeValue(forKey: id)?.resume(returning: sessions)
        case .result(let result):
            if result.id.hasPrefix("chat.follow:") {
                followers[String(result.id.dropFirst("chat.follow:".count))]?.follower?.refused(result.message ?? "This chat isn't on \(NodeNames.name(alias)) any more")
            } else if let wait = uploadWaits.removeValue(forKey: result.id) {
                wait.resume(returning: result)
            } else if let wait = pieceWaits.removeValue(forKey: result.id) {
                wait.resume(returning: nil)
            } else if result.code == .unknownRef, waiting[result.id] != nil, sentNow[result.id] != nil, askedAgain.insert(result.id).inserted {
                inFlight.remove(result.id)
                askAgain.append(result.id)
            } else if resend[result.id] != nil, waiting[result.id] == nil {
                inFlight.remove(result.id)
                answered(result.id)
            } else if inFlight.remove(result.id) != nil || waiting[result.id] != nil {
                if wantRaw.remove(result.id) != nil { raws[result.id] = raw }
                if calls.contains(result.id) { answers[result.id] = try? JSONDecoder().decode(ChatCallResult.self, from: raw) }
                waiting.removeValue(forKey: result.id)?.resume(returning: result)
                if wantsNet { preferNet() }
            } else if result.id.hasSuffix(HostWire.doneSuffix) {
                early[result.id] = result
            } else if !result.ok, let ending = waiting.removeValue(forKey: result.id + HostWire.doneSuffix) { ending.resume(returning: result) }
        case .unknown(let type) where type == HostWire.syncChanged:
            if let folder = HostWire.syncFolder(raw) { syncReaders[folder]?(raw) }
        case .unknown(let type) where type == BoxToolCall.type:
            toolCall(raw)
        case .unknown(let type) where type == FilesChanged.type:
            filesChanged(raw)
        case .unknown(let type) where type == FilesHits.type:
            filesHits(raw)
        case .unknown(let type) where type == FilesProgress.type:
            filesProgress(raw)
        case .unknown(let type) where type == FilesUsage.type:
            filesUsage(raw)
        case .unknown(let type) where type == UpdateWire.result:
            if let result = try? JSONDecoder().decode(UpdateWire.Result.self, from: raw) { BoxUpdates.shared.answered(alias, result) }
        case .unknown(let type) where type == UpdateWire.get:
            if let get = try? JSONDecoder().decode(UpdateWire.Get.self, from: raw) {
                if BoxUpdates.shared.isPush(get.id) {
                    Task { [weak self] in
                        let piece = await BoxUpdates.shared.pushPiece(get)
                        self?.post(StreamWire.encode(piece))
                    }
                } else {
                    post(StreamWire.encode(BoxUpdates.shared.piece(get)))
                }
            }
        case .unknown(let type) where type == JobWire.result:
            if let result = try? JSONDecoder().decode(JobWire.Result.self, from: raw) { jobWaits.removeValue(forKey: result.id)?.resume(returning: result) }
        case .unknown(let type) where type == UsageWire.page:
            if let page = try? JSONDecoder().decode(UsageWire.Page.self, from: raw) { usageWaits.removeValue(forKey: page.id)?.resume(returning: page) }
        case .unknown(let type) where type == NetNodeWire.type:
            if let node = NetNodeWire.decode(raw) {
                nodeDial = transportDial
                activeRouter?.said(node, on: self)
            }
        case .unknown(let type) where type == NetSwitchWire.result:
            if let result = DevicesWire.decode(NetSwitchWire.Result.self, raw) {
                netSwitchWaits.removeValue(forKey: result.id)?.resume(returning: result)
                if wantsNet { preferNet() }
            }
        case .unknown(let type) where type == RekeyWire.changed:
            if let change = DevicesWire.decode(RekeyWire.Changed.self, raw) { KeyChanges.shared.heard(change) }
        case .unknown(let type) where type == RekeyWire.result:
            if let result = DevicesWire.decode(RekeyWire.Result.self, raw), let rekey = rekeyWaits.removeValue(forKey: result.id) {
                if result.ok { rekey.taken() }
                rekey.wait.resume(returning: result)
            }
        case .unknown(let type) where type == DevicesWire.pending:
            if let list = DevicesWire.decode(DevicesWire.Pending.self, raw) {
                if list.pending != pendingDevices { pendingDevices = list.pending }
                NodeDirectory.shared.keepPending(list.pending, forKey: alias)
            }
        case .unknown(let type) where type == DevicesWire.result:
            if let result = DevicesWire.decode(DevicesWire.Result.self, raw) { Self.devicesResult?(self, result) }
        case .unknown(let type) where type == ServiceWire.ask:
            if let ask = DevicesWire.decode(ServiceWire.Ask.self, raw) { Self.serviceAsked?(self, ask) }
        case .blobChunk(let id, _, let offset, let total, let data):
            pieceWaits.removeValue(forKey: id)?.resume(returning: (offset, total, data))
        case .unknown(let type) where type == ServiceWire.answer:
            if let over = DevicesWire.decode(ServiceWire.Answer.self, raw) { Self.serviceAskOver?(self, over.id) }
        default:
            break
        }
        if let gh = HostWire.ghSignedIn(message, raw: raw), gh != ghSignedIn { ghSignedIn = gh }
    }

    private func applied(_ rev: Int) {
        boxAt = boxEpoch.map { LinkMessage.Cursor(epoch: $0, rev: rev) }
        let again = askAgain
        askAgain = []
        for id in again where waiting[id] != nil {
            guard let data = sentNow[id] else { continue }
            inFlight.insert(id)
            put(data, urgent: urgentIds.contains(id))
        }
    }

    private func linkedUp(changed: Set<String>) {
        becameReady()
        sayPace()
        if let box = BoxUpdates.Box(self) { BoxUpdates.shared.linkedUp(box) }
        BoxStops.shared.linkedUp(alias, self)
        for (id, entry) in followers where changed.contains(id) {
            entry.follower?.meta(self.chats[id])
        }
        for watcher in snapshotWatchers.values { watcher() }
        for watcher in metaWatchers.values { watcher(Array(self.chats.keys)) }
        for watcher in tabWatchers.values { watcher() }
        saveSoon()
    }

    private func becameReady() {
        guard !ready else { return }
        ready = true
        failedDials = 0
        quickTries = 0
        onlineTries = []
        restartWaits = []
        everyNode = false
        if trying != nil { trying = nil }
        if !tried.isEmpty { tried = [] }
        if gaveUp { gaveUp = false }
        (linkId, linkUp) = (LogTurns.make(), Date())
        activeRouter?.ready(self)
        if route == .net {
            let failures = netFailures
            clearNetHold()
            netFailures = failures
            Self.netUps += 1
            netUpAt = Self.netUps
        }
        if refusedOnNet, case .ssh? = route, transport is NetTransport {
            refusedOnNet = false
            HostLog.note(alias, "korenet", "re-keyed over SSH")
            Task { @MainActor [weak self] in self?.preferNet() }
        }
        phase = .online
        lastHeard = nil
        lateHello = false
        for (windowId, chatId) in shownTabs.sorted(by: { $0.key < $1.key }) { sendShown(windowId, chatId.isEmpty ? nil : chatId) }
        for watcher in Array(linkWatchers.values) { watcher(true) }
        for follower in liveFollowers {
            askEvents(follower)
            follower.linked(true)
        }
        if !fileWatchers.isEmpty {
            Task { [weak self] in
                await self?.sendWatches()
                for watcher in self?.fileWatchers.values.map({ $0 }) ?? [] { watcher.changed?(BoxChange(folders: watcher.folders)) }
            }
        }
        for (id, entry) in kept where HostCache.now().timeIntervalSince(entry.at) >= HostCache.sendLifetime { outbox.removeAll { $0.id == id }; finish(id, ok: false, message: HostCache.expiredLine) }
        let queued = outbox.filter { urgentIds.contains($0.0) } + outbox.filter { !urgentIds.contains($0.0) }
        outbox = []
        for (id, payload) in queued {
            inFlight.insert(id)
            put(payload, urgent: urgentIds.contains(id))
        }
        armWatchdog()
        look()
        pinger?.cancel()
        let stable = stableAfter
        let sleep = sleep
        pinger = Task { [weak self] in
            await sleep(stable)
            guard let self, !Task.isCancelled, self.ready else { return }
            self.attempts = 0
            self.quickTries = 0
            if self.route == .net { self.netFailures = 0 }
        }
        if boxMinor >= 12, control == .full { pullUsage() }
        if caps.contains(DevicesWire.mergeCap) { Self.devicesCatchUp?(self) }
        if caps.contains(LinkLogins.cap) { Self.loginsReady?(self) }
    }

    private func answered(_ id: String) {
        guard resend.removeValue(forKey: id) != nil else { return }
        let wasKept = kept.removeValue(forKey: id) != nil
        if wasKept { keepOutbox() }
    }

    private func keepOutbox() {
        guard !cacheHeld else { return heldWrites = true }
        let kept = self.kept.compactMap { id, entry in
            resend[id].map { HostCache.Pending(id: id, payload: $0, at: entry.at, chatId: entry.chatId) }
        }.sorted { HostCache.sendOrder($0.id, $1.id) }
        cache.saveOutbox(kept)
    }

    private func refuse(_ reason: Refused) {
        phase = .refused(reason)
        restartWaits = []
        let why = reason.line(name)
        endSideLinks()
        let transport = transport
        if linkUp != nil { endLink("refused") }
        teardown()
        transport?.close()
        for (id, _) in outbox { finish(id, ok: false, message: why) }
        outbox = []
        for id in Array(waiting.keys) { finish(id, ok: false, message: why) }
        inFlight = []
        HostLog.note(alias, "refused", why)
    }

    private func finish(_ id: String, ok: Bool, message: String) {
        waiting.removeValue(forKey: id)?.resume(returning: LinkMessage.Result(id: id, ok: ok, code: .unknown, message: message))
    }

    private var liveFollowers: [any HostFollower] {
        followers = followers.filter { $0.value.follower != nil }
        return followers.values.compactMap(\.follower)
    }

    private func saveSoon() {
        guard !saveQueued else { return }
        saveQueued = true
        let sleep = sleep
        Task { [weak self] in
            await sleep(.seconds(1))
            guard let self else { return }
            self.saveQueued = false
            self.saveNow()
        }
    }

    private func saveNow() {
        guard !forgotten else { return }
        guard !cacheHeld else { return heldWrites = true }
        do {
            var state = HostCache.State()
            state.windows = self.windows
            state.chats = self.chats.values.sorted { $0.id < $1.id }
            state.clis = self.clis
            state.providers = self.providers
            state.folders = self.folders
            state.updated = self.heardAt?.timeIntervalSince1970
            state.usageCursor = self.usageCursor
            state.attnAt = self.attention.heardAt
            self.cache.save(state)
        }
    }

    @discardableResult
    package func preferNet() -> Bool {
        guard users > 0, ready, case .ssh? = route, let router = activeRouter, !netHeldOff, !refusedOnNet else { return true }
        guard router.canDial(self) else {
            netWhenDialable = true
            return false
        }
        netWhenDialable = false
        if caps.contains(LinkStandby.cap) {
            guard netSwitchWaits.isEmpty else {
                wantsNet = true
                return true
            }
            wantsNet = false
            standBy(router)
            return true
        }
        guard inFlight.isEmpty, outbox.isEmpty, uploadWaits.isEmpty, pieceWaits.isEmpty, netSwitchWaits.isEmpty else {
            wantsNet = true
            return true
        }
        wantsNet = false
        switching = true
        HostLog.note(alias, "korenet", "moving the link to KoreNet")
        drop("moving to KoreNet")
        return true
    }

    func netDialable() {
        guard netWhenDialable else { return }
        preferNet()
    }

    package func peerOnline(cameOnline: Bool = false) {
        guard users > 0 else { return }
        if cameOnline { nodeOnlines += 1 }
        if cameOnline, netHeldOff {
            netHeldOff = false
            netRetry?.cancel()
            netRetry = nil
            netFailures = 0
        }
        if transport == nil {
            guard wanted else { return }
            guard takeQuickDial() else { return }
            redial?.cancel()
            redial = nil
            if startAfresh() { attempts = 0 }
            failedDials = 0
            onlineTries = Self.onlineWaits
            dial()
        } else if case .ssh? = route, ready, !netHeldOff, !refusedOnNet, takeQuickDial() {
            preferNet()
        }
    }

    package func ownRouteCameUp() {
        dials += 1
        ownUp = dials
    }

    package func probe(_ why: String) { probe(why, wait: probeWait) }

    private func probe(_ why: String, wait: Duration, asked: Int = 0) {
        guard users > 0 else { return }
        guard let transport else {
            if redial != nil || parked {
                redial?.cancel()
                redial = nil
                if parked { attempts = 0 }
                dial()
            }
            return
        }
        guard ready else { return }
        guard probing == nil else { return probeWhy = Self.patientProbes.contains(why) ? why : probeWhy }
        probeWhy = why
        serial += 1
        probes += 1
        let heard = heardCount
        probeAsked = "p\(serial)"
        probeSentAt = now()
        put(HostWire.foldersList(id: "p\(serial)"))
        let sleep = sleep
        let wait = max(wait, (roundTrip ?? .zero) * Self.roundTrips)
        probing = Task { [weak self] in
            await sleep(wait)
            guard let self, !Task.isCancelled, self.transport === transport else { return }
            self.probing = nil
            guard self.heardCount == heard else { return }
            let why = self.probeWhy
            if let at = self.bulkAt, self.now() - at < self.bulkAlive, self.bulkAsks < Self.bulkAsksMax {
                self.bulkAsks += 1
                HostLog.note(self.alias, "probe late", "bytes moving · asked again")
                return self.probe(why, wait: wait * 2)
            }
            if Self.patientProbes.contains(why), asked < (self.shownBy.isEmpty ? Self.patientAsksMax : Self.patientAsksShown) {
                HostLog.note(self.alias, "probe late", "\(why) · asked again")
                return self.probe(why, wait: max(wait, self.probeWait) * 2, asked: asked + 1)
            }
            HostLog.note(self.alias, "probe unanswered", why)
            if self.route == .net { self.netDead = true }
            self.drop("no answer to a check (\(why))")
        }
    }

    private func tookRoundTrip(_ sample: Duration) {
        roundTrip = roundTrip.map { ($0 * 3 + sample) / 4 } ?? sample
        sayPace()
    }

    @ObservationIgnored private var droppedAt: ContinuousClock.Instant?
    @ObservationIgnored package var flakyFor: Duration = .seconds(60)
    @ObservationIgnored package private(set) var paceSaid: LinkPace?
    @ObservationIgnored private var paceAgain: Task<Void, Never>?

    package var flaky: Bool { droppedAt.map { now() - $0 < flakyFor } ?? false }

    private func sayPace() {
        guard ready, transport != nil, caps.contains(LinkPace.cap), let roundTrip else { return }
        let flaky = self.flaky
        let pace = LinkPace.of(roundTrip: roundTrip, flaky: flaky, backlog: 0)
        if flaky, paceAgain == nil, let droppedAt {
            let sleep = sleep, wait = droppedAt + flakyFor - now()
            paceAgain = Task { [weak self] in
                await sleep(max(wait, .zero))
                guard !Task.isCancelled, let self else { return }
                self.paceAgain = nil
                self.sayPace()
            }
        }
        guard pace != paceSaid else { return }
        paceSaid = pace
        put(LinkPace.message(roundTrip: roundTrip, flaky: flaky))
    }

    package func onScreen(_ key: String, _ shown: Bool) {
        let before = !shownBy.isEmpty
        if shown { shownBy.insert(key) } else { shownBy.remove(key) }
        guard before != !shownBy.isEmpty else { return }
        if shownBy.isEmpty {
            looker?.cancel()
            looker = nil
        } else {
            probe("on screen")
            look()
        }
    }

    package var shown: Bool { !shownBy.isEmpty }

    private func look() {
        guard looker == nil, ready, !shownBy.isEmpty, let transport else { return }
        let (sleep, every) = (sleep, onScreenCheck)
        let start = talked
        looker = Task { [weak self] in
            var last = start
            while !Task.isCancelled {
                await sleep(every)
                guard !Task.isCancelled, let self, self.transport === transport, self.ready, !self.shownBy.isEmpty else { return }
                if self.talked != last {
                    last = self.talked
                    continue
                }
                self.probe("on screen", wait: self.onScreenWait)
            }
        }
    }

    package func sayShown(_ windowId: String, chatId: String?) {
        guard shownTabs[windowId] != chatId ?? "" else { return }
        shownTabs[windowId] = chatId ?? ""
        sendShown(windowId, chatId)
    }

    package func forgetShown(_ windowId: String) {
        guard let was = shownTabs.removeValue(forKey: windowId), !was.isEmpty else { return }
        sendShown(windowId, nil)
    }

    private func sendShown(_ windowId: String, _ chatId: String?) {
        guard ready, transport != nil, caps.contains(WindowShown.cap) else { return }
        serial += 1
        var fields: [String: Any] = ["windowId": windowId]
        if let chatId { fields["chatId"] = chatId }
        put(HostWire.command(id: "shown\(serial).\(tag)", type: ControlKind.windowShown.rawValue, fields))
    }

    package func onSelect(_ windowId: String, _ read: (@MainActor (String) -> Void)?) {
        let key = BoxStreams.select(windowId)
        guard let read else {
            boxReaders[key] = nil
            return
        }
        boxReaders[key] = { data in
            if let select = try? JSONDecoder().decode(WindowShown.Select.self, from: data) { read(select.chatId) }
        }
    }

    package static func probeAll(_ why: String) {
        for connection in open.values { connection.probe(why) }
    }

    package static func networkChanged() {
        for connection in open.values { connection.networkChanged() }
    }

    package func networkChanged() {
        let fresh = startAfresh()
        if transport == nil {
            failedDials = 0
            if fresh { attempts = 0 }
        }
        if fresh { quickTries = Self.quickTriesAfterNetwork }
        if transport == nil, users > 0, redial != nil || parked, !takeQuickDial() { return }
        probe("network")
    }

    private func startAfresh() -> Bool {
        let now = ContinuousClock.now
        if let freshAt, now - freshAt < Self.freshAtMostEvery { return false }
        freshAt = now
        return true
    }

    private func takeQuickDial() -> Bool {
        let now = ContinuousClock.now
        quickDials.removeAll { now - $0 >= Self.quickSpan }
        guard quickDials.count < Self.quickDialsMax else { return false }
        quickDials.append(now)
        return true
    }

    private func armWatchdog() {
        guard watchdog == nil, !inFlight.isEmpty else { return }
        let watched = inFlight
        let (sleep, wait) = (sleep, unansweredAfter)
        watchdog = Task { [weak self] in
            await sleep(wait)
            guard let self, !Task.isCancelled else { return }
            self.watchdog = nil
            if !self.inFlight.isDisjoint(with: watched) { self.probe("unanswered") }
            self.armWatchdog()
        }
    }

    private func pullUsage() {
        guard usagePull == nil else { return }
        usagePull = Task { [weak self] in
            await self?.pullUsagePages()
            self?.usagePull = nil
        }
    }

    package func catchUpUsage() async {
        guard boxMinor >= 12, control == .full else { return }
        pullUsage()
        await usagePull?.value
    }

    private func pullUsagePages() async {
        for _ in 0..<100 {
            guard let page = await usagePage(after: usageCursor) else { return }
            for line in page.lines {
                if line.isPlan {
                    if let snapshot = Self.planSnapshot(line, key: alias, source: "box") { Self.planSink(snapshot) }
                } else {
                    await Self.usageSink(Self.forwarded(line, key: alias, title: chats[line.chat]?.title))
                }
            }
            usageCursor = page.cursor
            saveSoon()
            guard page.more, !page.lines.isEmpty else { return }
        }
    }

    package static func catchUpBoxUsage() async {
        await withTaskGroup(of: Void.self) { group in
            for connection in linked where !connection.forgotten { group.addTask { await connection.catchUpUsage() } }
        }
    }

    package func job(_ ask: JobWire.Ask) async -> JobWire.Result? {
        guard ready, transport != nil, caps.contains(JobWire.cap) else { return nil }
        serial += 1
        let id = "j\(serial).\(tag)"
        var ask = ask
        ask.id = id
        put(StreamWire.encode(ask))
        let (sleep, wait) = (sleep, JobWire.limit(ask.job) + .seconds(30))
        let timeout = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled else { return }
            self?.jobWaits.removeValue(forKey: id)?.resume(returning: nil)
        }
        let result = await withCheckedContinuation { jobWaits[id] = $0 }
        timeout.cancel()
        return result
    }

    private func usagePage(after cursor: Int?) async -> UsageWire.Page? {
        guard ready, transport != nil else { return nil }
        serial += 1
        let id = "u\(serial).\(tag)"
        ask(id, StreamWire.encode(UsageWire.Since(id: id, cursor: cursor, plan: true)))
        let (sleep, wait) = (sleep, handshakeLimit)
        let timeout = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled else { return }
            self?.usageWaits.removeValue(forKey: id)?.resume(returning: nil)
        }
        let page = await withCheckedContinuation { usageWaits[id] = $0 }
        timeout.cancel()
        return page
    }

    package static var isPaused: @MainActor (String) -> Bool = { NetPauses.shared.contains($0) }
    @ObservationIgnored package var isPaused: @MainActor (String) -> Bool = { HostConnection.isPaused($0) }

    package func takeOffline() {
        guard phase != .refused(.paused) else { return }
        refuse(.paused)
        HostLog.note(alias, "taken offline", nil)
    }

    package func bringOnline() {
        guard phase == .refused(.paused) else { return }
        phase = .idle
        attempts = 0
        if users > 0 { dial() }
    }

    package func rekey(_ ask: RekeyWire.Ask, taken: @escaping @MainActor () -> Void) async -> RekeyWire.Result? {
        guard ready, transport != nil else { return nil }
        put(DevicesWire.encode(ask))
        return await withCheckedContinuation { rekeyWaits[ask.id] = ($0, taken) }
    }

    package func noteKey(_ line: String?) {
        if keyNote != line { keyNote = line }
    }

    func setBoxNet(_ on: Bool) async -> NetSwitchWire.Result? {
        guard ready, transport != nil else { return nil }
        serial += 1
        let id = "n\(serial).\(tag)"
        put(DevicesWire.encode(NetSwitchWire.Set(id: id, on: on)))
        return await withCheckedContinuation { netSwitchWaits[id] = $0 }
    }

    package func relink(_ why: String) {
        clearNetHold()
        guard transport != nil else { return }
        if route == .net, !ready { return }
        if case .ssh? = route, ready, activeRouter != nil {
            HostLog.note(alias, "relink", why)
            if preferNet() { return }
        }
        redialNow = true
        drop(why)
    }

    func keyTaken() {
        guard refusedOnNet else { return }
        refusedOnNet = false
        HostLog.note(alias, "korenet", "re-keyed over SSH")
    }

    private func clearNetHold() {
        netRetry?.cancel()
        netRetry = nil
        netHeldOff = false
        netFailures = 0
    }

    private func holdNet(_ failures: Int) {
        netHeldOff = true
        netRetry?.cancel()
        let sleep = sleep, after = netRetryAfter * (1 << min(max(failures - 1, 0), 3))
        netRetry = Task { [weak self] in
            await sleep(after)
            guard !Task.isCancelled, let self else { return }
            self.netHeldOff = false
            self.preferNet()
        }
    }

    private final class Standby {
        let transport: any HostTransport
        let dial: Int
        var onlines = 0
        var at: LinkMessage.Cursor?
        var frames: [Data] = []
        var held = 0
        var probe: String?
        var pump: Task<Void, Never>?
        var timer: Task<Void, Never>?

        init(_ transport: any HostTransport, dial: Int) {
            self.transport = transport
            self.dial = dial
        }
    }

    private final class Retiring {
        let transport: any HostTransport
        var owed: Set<String>
        var timer: Task<Void, Never>?

        init(_ transport: any HostTransport, owed: Set<String>) {
            self.transport = transport
            self.owed = owed
        }
    }

    @ObservationIgnored private var standby: Standby?
    @ObservationIgnored private var retiring: Retiring?
    @ObservationIgnored private(set) var dialsBeside = false
    @ObservationIgnored var retireAfter: Duration = .seconds(30)
    static let standbyHeldMax = 8 << 20
    @ObservationIgnored private(set) var netMoves = 0
    var standingBy: Bool { standby != nil }
    var retiringOpen: Bool { retiring != nil }

    private func standBy(_ router: any NetRouter) {
        guard standby == nil, retiring == nil else { return }
        dialsBeside = true
        let made = router.transport(for: self)
        dialsBeside = false
        guard let made else { return }
        dials += 1
        let next = Standby(made, dial: dials)
        next.onlines = nodeOnlines
        next.at = boxAt
        standby = next
        HostLog.note(alias, "korenet", "dialling KoreNet beside the SSH link")
        do {
            try made.start()
        } catch {
            return standbyFailed("couldn't start: \(error.localizedDescription)")
        }
        next.pump = Task { [weak self] in
            for await event in made.events {
                guard let self else { return }
                if self.transport === made {
                    switch event {
                    case .frame(let data): self.take(data)
                    case .closed(let reason): self.dropped(reason)
                    }
                } else if self.standby === next {
                    switch event {
                    case .frame(let data): self.standbyTook(data, next)
                    case .closed(let reason): self.standbyFailed(reason ?? "closed")
                    }
                } else {
                    return
                }
            }
        }
        let sleep = sleep, limit = handshakeLimit + probeWait
        next.timer = Task { [weak self] in
            await sleep(limit)
            guard !Task.isCancelled, let self, self.standby === next else { return }
            self.standbyFailed("no answer")
        }
    }

    private func standbyTook(_ frame: Data, _ next: Standby) {
        guard let data = try? LinkZip.unpack(frame, max: LinkFrame.outboundMax) else { return standbyFailed("a frame Kore couldn't read") }
        if let probe = next.probe, case .folders(let id, _)? = try? HostWire.decode(data), id == probe {
            return swap(next)
        }
        switch LinkBytes.type(data) {
        case "bye": return standbyFailed("the box said bye")
        case "result", "chat.events": return
        default: break
        }
        next.frames.append(frame)
        next.held += frame.count
        guard next.held <= Self.standbyHeldMax else { return standbyFailed("too much before it answered") }
        if next.probe == nil, ["snapshot", "delta"].contains(LinkBytes.type(data)) {
            serial += 1
            let id = "m\(serial)"
            next.probe = id
            next.transport.send(HostWire.foldersList(id: id))
        }
    }

    private func standbyFailed(_ reason: String) {
        guard let next = standby else { return }
        standby = nil
        next.timer?.cancel()
        next.pump?.cancel()
        next.transport.close()
        if reason == "bye unknown", transport != nil, ready {
            HostLog.note(alias, "korenet", "KoreNet beside SSH refused this Mac's key · moving the link to re-key")
            switching = true
            drop("moving to KoreNet")
            return
        }
        if nodeOnlines > next.onlines {
            HostLog.note(alias, "korenet", "KoreNet beside SSH didn't come up (\(reason)) · a node came online meanwhile, dialling it")
            preferNet()
            return
        }
        HostLog.note(alias, "korenet", "KoreNet beside SSH didn't come up (\(reason)) · SSH stays")
        netFailures += 1
        holdNet(netFailures)
    }

    private func swap(_ next: Standby) {
        standby = nil
        next.timer?.cancel()
        guard let old = transport, ready else {
            next.transport.close()
            return
        }
        netMoves += 1
        HostLog.note(alias, "korenet", "moved the link to KoreNet")
        lane.flush()
        reads = reads.filter { pieceWaits[$0.key] != nil || usageWaits[$0.key] != nil || folderAsks[$0.key] != nil || historyAsks[$0.key] != nil }
        let asked = reads.sorted { $0.key < $1.key }
        retire(old, owed: inFlight.union(uploadWaits.keys).union(jobWaits.keys).union(rekeyWaits.keys))
        inFlight = []
        endLink("moved to KoreNet")
        pinger?.cancel()
        probing?.cancel()
        probing = nil
        looker?.cancel()
        looker = nil
        transport = next.transport
        transportDial = next.dial
        route = .net
        pump = next.pump
        lane = LinkZipLane(bytes: linkBytes)
        next.transport.send(LinkStandby.take)
        catchingUpFrom = next.at
        for frame in next.frames { take(frame) }
        catchingUpFrom = nil
        for (_, payload) in asked { put(payload) }
        paceSaid = nil
        sayPace()
        (linkId, linkUp) = (LogTurns.make(), Date())
        activeRouter?.ready(self)
        let failures = netFailures
        clearNetHold()
        netFailures = failures
        Self.netUps += 1
        netUpAt = Self.netUps
        for (windowId, chatId) in shownTabs.sorted(by: { $0.key < $1.key }) { sendShown(windowId, chatId.isEmpty ? nil : chatId) }
        for watcher in Array(linkWatchers.values) { watcher(true) }
        for follower in liveFollowers { askEvents(follower) }
        if caps.contains(DevicesWire.mergeCap) { Self.devicesCatchUp?(self) }
        if !fileWatchers.isEmpty {
            Task { [weak self] in
                await self?.sendWatches()
                for watcher in self?.fileWatchers.values.map({ $0 }) ?? [] { watcher.changed?(BoxChange(folders: watcher.folders)) }
            }
        }
        armWatchdog()
        look()
        let stable = stableAfter, sleep = sleep
        pinger = Task { [weak self] in
            await sleep(stable)
            guard let self, !Task.isCancelled, self.ready, self.route == .net else { return }
            self.attempts = 0
            self.quickTries = 0
            self.netFailures = 0
        }
    }

    private func retire(_ old: any HostTransport, owed: Set<String>) {
        let left = Retiring(old, owed: owed)
        retiring = left
        guard !owed.isEmpty else { return closeRetiring(left, closed: false) }
        let sleep = sleep, wait = retireAfter
        left.timer = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled, let self, self.retiring === left else { return }
            self.closeRetiring(left, closed: false)
        }
    }

    private func retiringTook(_ event: TransportEvent, _ left: Retiring) {
        switch event {
        case .closed:
            closeRetiring(left, closed: true)
        case .frame(let frame):
            guard let data = try? LinkZip.unpack(frame, max: LinkFrame.outboundMax), let inbound = try? HostWire.decode(data) else { return }
            switch inbound {
            case .folders(let id, let list):
                if folderAsks[id] != nil { answerFolders(id, list) }
                left.owed.remove(id)
            case .link(let message):
                switch message {
                case .result(let result):
                    left.owed.remove(result.id)
                    handle(message, raw: data)
                case .historyPage, .blobChunk:
                    handle(message, raw: data)
                    if let id = Self.answerID(data) { left.owed.remove(id) }
                case .unknown(let type) where Self.answers.contains(type):
                    handle(message, raw: data)
                    if let id = Self.answerID(data) { left.owed.remove(id) }
                default:
                    return
                }
            case .events, .box:
                return
            }
            if left.owed.isEmpty { closeRetiring(left, closed: false) }
        }
    }

    private static func answerID(_ data: Data) -> String? { ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["id"] as? String }
    private static let answers: Set<String> = [UsageWire.page, JobWire.result, NetSwitchWire.result, RekeyWire.result, UpdateWire.result]

    private func closeRetiring(_ left: Retiring, closed: Bool) {
        guard retiring === left else { return }
        retiring = nil
        left.timer?.cancel()
        if !closed {
            left.transport.send(HostWire.bye())
            left.transport.close()
        }
        for id in left.owed.sorted() {
            if let wait = jobWaits.removeValue(forKey: id) {
                wait.resume(returning: nil)
            } else if let rekey = rekeyWaits.removeValue(forKey: id) {
                rekey.wait.resume(returning: nil)
            } else if let wait = uploadWaits.removeValue(forKey: id) {
                wait.resume(returning: LinkMessage.Result(id: id, ok: false, code: .unknown, message: lostLine))
            } else if let data = resend[id] {
                if ready, transport != nil {
                    inFlight.insert(id)
                    put(data)
                } else {
                    outbox.append((id, data))
                }
            } else {
                finish(id, ok: false, message: lostLine)
            }
        }
    }

    private func endSideLinks() {
        if let next = standby {
            standby = nil
            next.timer?.cancel()
            next.pump?.cancel()
            next.transport.close()
        }
        if let left = retiring { closeRetiring(left, closed: false) }
    }

    package func holdCache() { cacheHeld = true }

    func releaseCache() {
        cacheHeld = false
        flushHeld()
    }

    package func rekey(to key: String) {
        let old = alias
        guard key != old else { return releaseCache() }
        if Self.open[old] === self {
            Self.open[old] = nil
            Self.open[key] = self
        }
        if Self.made[old] === self {
            Self.made[old] = nil
            Self.made[key] = self
        }
        alias = key
        cache = HostCache(alias: key, root: cache.root)
        if case .ssh = route { route = .ssh(alias: sshAlias, grant: grant) }
        HostLog.note(key, "rekeyed", old)
        cacheHeld = false
        heldWrites = false
        saveNow()
        keepOutbox()
    }

    private func flushHeld() {
        guard heldWrites else { return }
        heldWrites = false
        saveNow()
        keepOutbox()
    }

    package static var toolCalls: (@MainActor (HostConnection, BoxToolCall) async -> BoxToolResult)?

    private func toolCall(_ raw: Data) {
        guard control == .full, let call = try? JSONDecoder().decode(BoxToolCall.self, from: raw) else { return }
        let link = transport
        Task { [weak self] in
            guard let self else { return }
            var result = await Self.toolCalls?(self, call) ?? BoxToolResult(id: call.id, ok: false, code: "denied", text: "Kore's agent control is off.")
            result.id = call.id
            guard let link, self.transport === link, self.ready else { return }
            link.send(BoxTools.encode(result))
        }
    }

    package func windowId(of folder: String) -> String { Self.windowId(of: folder, folders) }

    package func window(of folder: String) -> LinkWindow? {
        let id = windowId(of: folder)
        return windows.first { $0.id == id }
    }

    package nonisolated static func windowId(of folder: String, _ folders: [BoxFolder]) -> String {
        folders.first { $0.path == folder }?.windowId ?? BoxFolder.windowId(folder)
    }

    package func chats(in folder: String) -> [ChatMeta] { Self.chats(in: folder, windows: windows, folders: folders) { chats[$0] } }

    package nonisolated static func chats(in folder: String, windows: [LinkWindow], folders: [BoxFolder], _ chat: (String) -> ChatMeta?) -> [ChatMeta] {
        let window = windowId(of: folder, folders)
        return windows.filter { $0.id == window || $0.path == folder }
            .flatMap { $0.tabs.flatMap { tab in tab.chatId.map { [$0] } ?? tab.board?.sections.flatMap(\.chatIds) ?? [] } }.compactMap(chat)
    }

    package func models(_ provider: String) -> [ModelOption] {
        (clis.first { $0.provider == provider }?.models ?? []).map {
            ModelOption(id: $0.id, name: $0.name, resolved: $0.name, efforts: $0.efforts, supportsAutoMode: $0.auto, supportsFastMode: $0.fast)
        }
    }
}

package enum HostLog {
    private static let log = KoreLog.named("hosts")

    package static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    nonisolated(unsafe) package static var tap: (@Sendable (String) -> Void)?

    package static func note(_ alias: String, _ what: String, _ detail: String?) {
        tap?([alias, what, detail].compactMap { $0 }.joined(separator: " "))
        log.write(what, ["host": alias, "reason": detail.flatMap(word)])
    }

    package static func audit(_ event: String, _ fields: KeyValuePairs<String, String?>) {
        log.write("audit " + event, fields)
    }
}

@MainActor @Observable
final class HeldLinks {
    static let shared = HeldLinks()
    var open: [String: HostConnection] = [:]
}
