import AgentTools
import Foundation
import KoreCore
import LinkProtocol
import src

package struct ChatRecord: Codable, Sendable, Equatable {
    package var adoptedMove: String?
    package var id: String
    package var provider: String
    package var folder: String
    package var title: String?
    package var session: String?
    package var mode: String?
    package var modelId: String?
    package var created: Int
    package var effort: String?
    package var controls: LinkProtocol.ChatControls?
    package var forkFrom: String?
    package var forkAt: String?
    package var closed: Bool?
    var closedAt: Double?
    package var draft: String?
    package var draftRev: Int?
    package var draftFiles: [DraftFile]?
    package var autoCompact: Int?
    package var archived: Bool?
    package var owner: ChatOwner?
    package var moving: MoveHold?
    package var transcript: String?
    package var from: String?
    package var copied: String?
    package var lastAt: Int64?
    package var last: String?
    package var account: String?
    package var arsenal: String?
    package var arsenalUntil: Int64?
    package var opener: ArsenalOpener?
    package var commands: [SlashCommand]?
    package var fast: Bool?
    package var planMode: Bool?
    package var planAllow: Bool?
    package var modeCeiling: Int?
    package var reminder: LinkReminder?
    package var reminderGen: Int?
    package var writer: String?
    var renamePending: Bool?
    var pendingTitle: String?
    var cliStarted: Bool?
    package var settingsAt: Int64?
    package var modeMost: String?
    package var alwaysAllowed: Bool?
    package var arsenalRev: Int?
    var arsenalByBox: Bool?
    package var origins: [String]?
    var archiveAtEnd: Bool?
    var openedAt: Double?
}

struct ChatAuthority: Codable, Equatable, Sendable {
    package var arsenal: String?
    package var arsenalUntil: Int64?
    package var rev: Int
    var byBox: Bool?
    package var versioned: Bool?
    package var openerGen: Int?
    var deviceClock: DeviceClock?
}

struct DeviceClock: Codable, Equatable, Sendable {
    package var boot: String
    package var mark: Int64
    package var spent: Int64
    package var length: Int64

    package func spent(at now: (boot: String, ms: Int64)) -> Int64 {
        spent + (now.boot == boot && now.ms >= mark ? now.ms - mark : 0)
    }
}

package struct MoveHold: Codable, Sendable, Equatable {
    package var moveId: String
    package var grant: String
    package var at: Double
    var name: String?
}

package struct LogLine: Codable, Sendable {
    package var e: LinkEntry?
    package var turn: LinkTurn?
    package var reset: Bool?
    package var files: [String]?
}

@MainActor
package final class HostChat {
    package private(set) var record: ChatRecord
    let folderURL: URL
    private let dir: URL
    package var entries: [LinkEntry] {
        readLogOnce()
        return stored
    }
    package var turns: [String: LinkTurn] {
        readLogOnce()
        return storedTurns
    }
    private var stored: [LinkEntry] = []
    private var storedTurns: [String: LinkTurn] = [:]
    private var index: [String: Int] = [:]
    private var storedFiles: [String: [String]] = [:]
    private var keptChanges: [String: Int] = [:]
    private var logRead = false
    private var expectingWake = false
    private var wakeKept: Int?
    private var wakeBase: Int?
    package private(set) var chat: Chat?
    private(set) var lastUsed = Date()
    private var log: FileHandle?

    package let stream: StreamLog
    var sentBy: [String: String] = [:]
    var answered: [(id: String, data: Data)] = []
    var calling: [String: [LinkClient]] = [:]
    private var ranIds = Set<String>()
    private var ranOrder: [String] = []
    static let answersKept = 64
    static let ranKept = 4096

    func keep(_ key: String, _ data: Data) {
        answered.append((key, data))
        if answered.count > Self.answersKept { answered.removeFirst(answered.count - Self.answersKept) }
        if ranIds.insert(key).inserted { ranOrder.append(key) }
        if ranOrder.count > Self.ranKept {
            let gone = ranOrder.count - Self.ranKept
            for old in ranOrder.prefix(gone) { ranIds.remove(old) }
            ranOrder.removeFirst(gone)
        }
    }

    func ran(_ key: String) -> Bool { ranIds.contains(key) }
    var arsenal: String? {
        get { arsenalEnded ? "own" : record.arsenal }
        set { setArsenal(newValue, until: newValue == record.arsenal ? record.arsenalUntil : nil) }
    }

    package static var now: @MainActor () -> Date = Date.init
    package static var at: @MainActor (Date, @escaping @MainActor () -> Void) -> Void = { date, work in
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(date.timeIntervalSinceNow, 0)) { MainActor.assumeIsolated { work() } }
    }

    var arsenalEnded: Bool {
        guard record.arsenal == "device" else { return false }
        guard let until = record.arsenalUntil else { return true }
        if Int64(Self.now().timeIntervalSince1970 * 1000) >= until { return true }
        if let clock = deviceClock { return clock.spent(at: Self.mono()) >= clock.length }
        return false
    }

    @discardableResult
    func setArsenal(_ tier: String?, until: Int64?, byBox: Bool = false, versioned: Bool = false) -> Bool {
        let until = tier == "device" ? until : nil
        if versioned, self.versioned != true {
            self.versioned = true
            if tier == record.arsenal && until == record.arsenalUntil {
                try? saveRecord()
                return lowerHeld == nil
            }
        }
        guard tier != record.arsenal || until != record.arsenalUntil else { return lowerHeld == nil }
        let before = (tier: record.arsenal, until: record.arsenalUntil)
        record.arsenal = tier
        record.arsenalUntil = until
        record.arsenalRev = (record.arsenalRev ?? 0) + 1
        record.arsenalByBox = byBox ? true : nil
        if let until {
            let now = Self.mono()
            deviceClock = DeviceClock(boot: now.boot, mark: now.ms, spent: 0, length: max(0, until - Int64(Self.now().timeIntervalSince1970 * 1000)))
        } else {
            deviceClock = nil
        }
        tierChanged?(self)
        if saveTier() {
            endArsenalOnTime()
            return true
        }
        if Self.raises(from: before, to: (tier, until)) {
            record.arsenal = before.tier
            record.arsenalUntil = before.until
            record.arsenalRev = (record.arsenalRev ?? 0) + 1
            record.arsenalByBox = true
        }
        holdLower()
        endArsenalOnTime()
        return false
    }

    nonisolated static func raises(from: (tier: String?, until: Int64?), to: (tier: String?, until: Int64?)) -> Bool {
        let was = AgentTier(rawValue: from.tier ?? "off") ?? .off
        let now = AgentTier(rawValue: to.tier ?? "off") ?? .off
        return now > was || (now == .device && was == .device && (to.until ?? 0) > (from.until ?? 0))
    }

    package private(set) var versioned: Bool?
    private(set) var lowerHeld: Date?
    package private(set) var openerGen: Int?
    private(set) var deviceClock: DeviceClock?
    package static var mono: @MainActor () -> (boot: String, ms: Int64) = { HostClock.mono() }
    var arsenalTold: String??
    var heldChanged: ((HostChat) -> Void)?
    var tierChanged: ((HostChat) -> Void)?
    package var agentRulesHome: URL?
    var rulesChanged: ((HostChat) -> Void)?

    package var agentRules: [AgentRules.Rule] {
        if record.provider == "codex" { return AgentRules.codex(chat: id, home: agentRulesHome) }
        return AgentRules.has(folder: record.folder) ? AgentRules.claude(folder: record.folder) : []
    }

    func revokeAgentRule(_ rule: String) {
        try? AgentRules.revoke(rule, provider: record.provider, folder: record.folder, chat: id, home: agentRulesHome)
        HostJournal.note("agent rule revoked", ["chat": id, "rule": rule])
        rulesChanged?(self)
    }
    private var authoritySaved: ChatAuthority?
    private(set) var loadedUnmarked = false
    package static var write: @MainActor (Data, URL) throws -> Void = { data, url in try HostPaths.privateFile(data, to: url) }
    nonisolated static let heldRetry: TimeInterval = 5
    nonisolated static let heldLine = "Its Arsenal tier was lowered on the box and isn't saved yet: it can't be raised until it is."

    var authority: ChatAuthority {
        ChatAuthority(
            arsenal: record.arsenal, arsenalUntil: record.arsenalUntil, rev: record.arsenalRev ?? 0, byBox: record.arsenalByBox,
            versioned: versioned, openerGen: openerGen, deviceClock: deviceClock)
    }

    private func saveTier() -> Bool {
        do {
            try saveRecord()
            return true
        } catch {
            return false
        }
    }

    private func holdLower() {
        let first = lowerHeld == nil
        lowerHeld = lowerHeld ?? Self.now()
        guard first else { return }
        HostJournal.note("arsenal lower not saved", ["chat": id, "tier": record.arsenal ?? "off"])
        stamp()
        heldChanged?(self)
        retryHeldSoon()
    }

    private func retryHeldSoon() {
        Self.at(Self.now().addingTimeInterval(Self.heldRetry)) { [weak self] in self?.retryHeld() }
    }

    func retryHeld() {
        guard lowerHeld != nil else { return }
        if saveTier() { return }
        retryHeldSoon()
    }

    nonisolated static func reconcile(_ record: inout ChatRecord, _ kept: ChatAuthority?) -> Bool? {
        if let kept {
            let same = kept.arsenal == record.arsenal && kept.arsenalUntil == record.arsenalUntil && (record.arsenalRev ?? kept.rev) == kept.rev
            if same {
                record.arsenalRev = kept.rev
                record.arsenalByBox = kept.byBox
            } else {
                record.arsenalRev = max(kept.rev, record.arsenalRev ?? 0) + 1
                record.arsenalByBox = true
            }
            return kept.versioned
        }
        if let rev = record.arsenalRev { return rev > 0 ? true : nil }
        if record.arsenal != nil || record.arsenalUntil != nil {
            record.arsenalRev = 1
            record.arsenalByBox = true
        }
        return nil
    }

    func endArsenalOnTime() {
        guard record.arsenal == "device" else { return }
        guard !arsenalEnded, let until = record.arsenalUntil else { return endArsenalIfDue() }
        var end = Date(timeIntervalSince1970: Double(until) / 1000)
        if let clock = deviceClock {
            let counted = Self.now().addingTimeInterval(max(Double(clock.length - clock.spent(at: Self.mono())) / 1000, 0))
            if counted < end.addingTimeInterval(-60) { end = counted }
        }
        Self.at(end) { [weak self] in self?.endArsenalIfDue() }
    }

    func endArsenalIfDue() {
        guard arsenalEnded else { return }
        record.arsenal = "own"
        record.arsenalUntil = nil
        record.arsenalRev = (record.arsenalRev ?? 0) + 1
        record.arsenalByBox = true
        deviceClock = nil
        stamp()
        try? saveRecord()
        tierChanged?(self)
        HostJournal.note("arsenal device ended", ["chat": id])
    }
    var carriedNote: String?
    package var arsenalOrigins: [String] = [] {
        didSet {
            chat?.arsenalOrigins = arsenalOrigins
            let kept = arsenalOrigins.isEmpty ? nil : Array(arsenalOrigins.prefix(Self.originsKept))
            if record.origins != kept {
                record.origins = kept
                try? saveRecord()
            }
        }
    }
    nonisolated static let originsKept = 16
    var serverGiven: Bool?
    private var rowBy: [(id: String, by: String)] = []

    var sidesOf: @MainActor () -> HostSides? = { nil }
    package var changed: ((HostChat, _ upserts: [LinkEntry], _ removed: [String], _ order: [String]?, _ turns: [LinkTurn], _ reset: Bool) -> Void)?

    init(record: ChatRecord, dir: URL) {
        self.record = record
        self.dir = dir
        folderURL = URL(fileURLWithPath: record.folder)
        stream = StreamLog(url: dir.appendingPathComponent("events.jsonl"))
        arsenalOrigins = record.origins ?? []
        stream.session = { [weak self] in self?.record.session }
        stream.context = { [weak self] in self?.chat?.context.usage }
        stream.droppedOnLoad = { [weak self] dropped in
            for message in dropped.reversed() where message.by == nil { self?.giveBack(message.text) }
        }
    }

    package var id: String { record.id }
    package var provider: ProviderDescriptor { Registry.provider(record.provider) ?? Registry.all[0] }
    package var title: String { chat?.title ?? record.title ?? provider.name }
    package var running: Bool { chat?.isBusy ?? false }
    package var gen: Int { record.owner?.gen ?? 0 }
    package var isReplica: Bool { record.owner.map { !$0.onBox } ?? false }
    package var isFrozen: Bool { record.moving != nil }
    package var ownedHere: Bool { !isReplica && !isFrozen && sidesOf()?.held(HostDaemon.standard(record.folder)) == nil }
    var followedByOthers = false
    package var cliRunning: Bool { chat != nil }
    package var idle: Bool {
        chat.map { !$0.isWorking && $0.queuedCount == 0 && $0.approvals.pending.isEmpty && $0.commands.summary.total == 0 } ?? true
    }

    static func create(
        provider: String, folder: String, modelId: String?, in chats: URL, fork: (from: String, at: String)? = nil, title: String? = nil,
        mode: String? = nil, effort: String? = nil, session: String? = nil, account: String? = nil,
        shape: ((inout ChatRecord) -> Void)? = nil
    ) throws -> HostChat {
        let id = UUID().uuidString.lowercased()
        var record = ChatRecord(
            id: id, provider: provider, folder: folder, title: title, session: session, mode: mode, modelId: modelId,
            created: Int(Date().timeIntervalSince1970), effort: effort)
        if provider == "claude" { record.account = account }
        record.forkFrom = fork?.from
        record.forkAt = fork?.at
        shape?(&record)
        let chat = HostChat(record: record, dir: chats.appendingPathComponent(id))
        try chat.saveRecord()
        return chat
    }

    static func load(_ dir: URL) -> HostChat? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
            var record = try? JSONDecoder().decode(ChatRecord.self, from: data)
        else { return nil }
        let kept = (try? Data(contentsOf: dir.appendingPathComponent(Self.authorityFile))).flatMap { try? JSONDecoder().decode(ChatAuthority.self, from: $0) }
        let versioned = Self.reconcile(&record, kept)
        let chat = HostChat(record: record, dir: dir)
        chat.loadedUnmarked = record.writer == nil
        chat.versioned = versioned
        chat.openerGen = kept?.openerGen
        if chat.record.arsenal == "device", var clock = kept?.deviceClock {
            let now = Self.mono()
            clock.spent = clock.spent(at: now)
            (clock.boot, clock.mark) = (now.boot, now.ms)
            chat.deviceClock = clock
        }
        if kept != chat.authority { try? chat.saveRecord() } else { chat.authoritySaved = kept }
        return chat
    }

    nonisolated static let authorityFile = "authority.json"

    // Write meta.json before the authority file: after a crash between them, load trusts meta's newer copy.
    func saveRecord() throws {
        record.writer = HostDaemon.version
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try Self.write(encoder.encode(record), dir.appendingPathComponent("meta.json"))
        if record.arsenal == "device", var clock = deviceClock {
            let mono = Self.mono()
            clock.spent = clock.spent(at: mono)
            (clock.boot, clock.mark) = (mono.boot, mono.ms)
            deviceClock = clock
        }
        let now = authority
        guard now != authoritySaved else { return }
        try Self.write(encoder.encode(now), dir.appendingPathComponent(Self.authorityFile))
        authoritySaved = now
        if lowerHeld != nil {
            lowerHeld = nil
            HostJournal.note("arsenal lower saved", ["chat": id, "tier": record.arsenal ?? "off"])
            heldChanged?(self)
        }
    }

    private var logURL: URL { dir.appendingPathComponent("log.jsonl") }

    private func readLogOnce() {
        guard !logRead else { return }
        logRead = true
        readLog()
    }

    private func readLog() {
        guard let data = try? Data(contentsOf: logURL) else { return }
        let decoder = JSONDecoder()
        for line in data.split(separator: 0x0A) {
            guard let item = try? decoder.decode(LogLine.self, from: line) else { continue }
            if item.reset == true {
                (stored, index, storedTurns, storedFiles) = ([], [:], [:], [:])
            }
            if let e = item.e { upsert(e) }
            if let e = item.e, let files = item.files { storedFiles[e.id] = files }
            if let t = item.turn { storedTurns[t.id] = t }
        }
    }

    func attachment(_ ref: String) -> (name: String, kind: LinkAttachment.Kind, path: String?, bytes: Data?)? {
        let parts = ref.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let at = Int(parts[1]), at >= 0 else { return nil }
        let entryId = String(parts[0])
        readLogOnce()
        guard let entry = index[entryId].map({ stored[$0] }), let shown = entry.attachments, shown.indices.contains(at)
        else { return nil }
        let path = storedFiles[entryId].flatMap { $0.indices.contains(at) ? $0[at] : nil }.flatMap { $0.isEmpty ? nil : $0 }
        let live = chat?.transcriptView.log.entries.first { $0.id.uuidString == entryId }?.attachments
        let bytes = live.flatMap { $0.indices.contains(at) ? $0[at].image : nil }
        return (shown[at].name, shown[at].kind, path ?? live.flatMap { $0.indices.contains(at) ? $0[at].url?.path : nil }, bytes)
    }

    private func upsert(_ e: LinkEntry) {
        if let at = index[e.id] {
            stored[at] = e
        } else {
            index[e.id] = stored.count
            stored.append(e)
        }
    }

    private func changesURL(_ turn: String) -> URL {
        dir.appendingPathComponent("changes", isDirectory: true).appendingPathComponent(turn.utf8.map { String(format: "%02x", $0) }.joined() + ".json")
    }

    static let changesKept = 4 * 1024 * 1024

    private func keepChanges(_ changes: [FileChange], of turn: String) {
        guard turn.utf8.count <= 128, let data = try? JSONEncoder().encode(changes), data.count <= Self.changesKept else { return }
        try? HostPaths.privateFolder(changesURL(turn).deletingLastPathComponent())
        try? HostPaths.privateFile(data, to: changesURL(turn))
    }

    func change(turn: String, path: String) -> FileChange? {
        let full = path.hasPrefix("/") ? path : folderURL.appendingPathComponent(path).standardizedFileURL.path
        var changes = chat?.transcriptView.log.changes(ofTurn: turn) ?? []
        if changes.isEmpty, turn.utf8.count <= 128, let data = try? Data(contentsOf: changesURL(turn)) {
            changes = (try? JSONDecoder().decode([FileChange].self, from: data)) ?? []
        }
        return changes.first { $0.path == full }
    }

    @discardableResult
    func prependEarlier(_ events: [ChatEvent]) -> Int {
        readLogOnce()
        let scratch = TranscriptLog()
        scratch.provider = provider
        for event in events { scratch.apply(event) }
        let reading = HostReading()
        var files: [String: [String]] = [:]
        let made = scratch.entries.filter { index[$0.id.uuidString] == nil }.map { e -> LinkEntry in
            if !e.attachments.isEmpty { files[e.id.uuidString] = e.attachments.map { $0.url?.path ?? "" } }
            return LinkProjection.entry(e, folder: folderURL, reading: reading)
        }
        guard !made.isEmpty else { return 0 }
        stored = made + stored
        index = Dictionary(uniqueKeysWithValues: stored.enumerated().map { ($1.id, $0) })
        storedFiles.merge(files) { kept, _ in kept }
        for (id, turn) in scratch.turns where storedTurns[id] == nil { storedTurns[id] = LinkProjection.turn(turn) }
        wakeKept = (wakeKept ?? 0) + made.count
        let lines = [LogLine(reset: true)] + stored.map { LogLine(e: $0, files: storedFiles[$0.id]) } + storedTurns.values.sorted { $0.startedAt < $1.startedAt }.map { LogLine(turn: $0) }
        write(lines, reset: true)
        changed?(self, [], [], nil, [], true)
        return made.count
    }

    var neverLogged: Bool {
        record.session != nil && record.forkFrom == nil && !FileManager.default.fileExists(atPath: logURL.path) && stream.isEmpty
            && (chat?.transcriptView.log.entries.isEmpty ?? true)
    }

    @discardableResult
    func readIn(_ page: PastPage) -> Bool {
        guard neverLogged, prependEarlier(page.events) > 0 else { return false }
        stream.restart(with: [.replayed(page.events), .earlierHistory(page.more)])
        if chat != nil { (expectingWake, wakeKept, wakeBase) = (true, nil, nil) }
        return true
    }

    private func write(_ lines: [LogLine], reset: Bool) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data()
        for line in lines {
            guard let json = try? encoder.encode(line) else { continue }
            data.append(json)
            data.append(0x0A)
        }
        if reset {
            try? log?.close()
            log = nil
            try? HostPaths.privateFile(data, to: logURL)
            return
        }
        if log == nil {
            if !FileManager.default.fileExists(atPath: logURL.path) { try? HostPaths.privateFile(Data(), to: logURL) }
            HostPaths.endOnNewline(logURL)
            log = try? FileHandle(forWritingTo: logURL)
            _ = try? log?.seekToEnd()
        }
        do {
            try log?.write(contentsOf: data)
        } catch {
            HostJournal.writeFailed(logURL, HostJournal.code(error))
        }
    }

    @discardableResult
    func live(services: HostServices) -> Chat {
        lastUsed = Date()
        if let chat { return chat }
        let fork = record.session == nil ? record.forkFrom.flatMap { from in record.forkAt.map { ForkPoint(from: from, at: $0) } } : nil
        let session = (record.session ?? fork?.from).map {
            SessionSummary(id: $0, agent: provider.historyAgent, title: record.title ?? "", updated: Date())
        }
        let chat = Chat(
            provider: provider, folder: folderURL, resume: session, fork: fork, modeMemory: ModeMemory(defaults: nil),
            compactMemory: AutoCompactMemory(defaults: nil), services: services)
        if let mode = record.mode {
            chat.controls.mode = LinkPolicy.cappedMode(mode, provider: provider.id, fullAccess: HostDaemon.rootRefusal(provider.id, mode) == nil)
        }
        chat.controls.arsenalCap = LinkPolicy.raiseCap.rawValue
        if provider.planToggle != nil, let on = record.planMode { chat.controls.planMode = on }
        if let on = record.planAllow { chat.controls.planAllow = on }
        if let ceiling = record.modeCeiling, chat.modeCeiling != ceiling { chat.setModeCeiling(ceiling) }
        chat.setModeMost(record.modeMost)
        chat.controls.mode = provider.held(chat.controls.mode, under: chat.modeCeiling, most: chat.modeMost)
        chat.alwaysAllowed = record.alwaysAllowed == true
        chat.copiedFrom = record.copied
        chat.hostKey = id
        defer { HostResourceGuard.current?.track() }
        chat.arsenalOrigins = arsenalOrigins
        chat.opener = record.opener
        if let title = record.title, !title.isEmpty { chat.adoptName(title) }
        chat.backendTap = { [weak self] event in
            self?.stream.raw(event)
            if case .controlsLoaded = event { self?.renameIfPending() }
        }
        chat.ownTap = { [weak self] event in self?.own(event) }
        chat.returnsToComposer = { [weak self] id, text in self?.returned(id, text) ?? false }
        chat.launchModel = record.modelId
        chat.launchEffort = record.effort
        chat.launchFastMode = record.fast
        if record.provider == "claude" {
            chat.launchEnvironment = { [weak self, weak services] in try services?.accountEnvironment?(self?.record.account) ?? [:] }
        } else if record.provider == "codex" {
            chat.launchEnvironment = { [weak services] in try services?.codexEnvironment?() ?? [:] }
        }
        if let point = record.autoCompact { chat.setAutoCompact(point == 0 ? nil : point) }
        if let used = record.controls?.contextUsed, let window = record.controls?.contextWindow, window > 0 {
            chat.context.seedFork(ContextUsage(used: used, window: window, autoCompacts: nil, at: Date()), filled: true)
        }
        expectingWake = session != nil && !entries.isEmpty
        (wakeKept, wakeBase) = (nil, nil)
        attach(chat)
        self.chat = chat
        setStarted(true)
        return chat
    }

    private func setStarted(_ on: Bool) {
        guard (record.cliStarted == true) != on else { return }
        record.cliStarted = on ? true : nil
        try? saveRecord()
    }

    func settleAfterCrash() {
        guard record.cliStarted == true, chat == nil else { return }
        _ = stream.isEmpty
        stream.flush()
        setStarted(false)
    }

    func attach(_ chat: Chat, replaced: Bool = false) {
        guard let transcript = chat.transcriptView as? HostTranscript else { return }
        transcript.onChange = { [weak self, weak chat] from, reset in
            guard let self, let chat else { return }
            self.changed(chat, from: from, reset: reset)
        }
        if replaced {
            expectingWake = false
            project(chat, from: 0, reset: true)
        }
    }

    var txFollowed = false {
        didSet {
            guard txFollowed, !oldValue, let chat else { return }
            projectWaiting(chat)
        }
    }
    private var waitingFrom: Int?
    private var waitingReset = false
    private var waitingQueued = false
    private var unwritten: Set<String> = []

    var pace: @MainActor () -> LinkPace = { .slow }
    private var projectedAt: ContinuousClock.Instant?
    private var txQueued = false

    private func changed(_ chat: Chat, from: Int, reset: Bool) {
        if txFollowed {
            let gap = Duration.seconds(1 / pace().perSecond)
            let now = ContinuousClock.now
            waitingFrom = min(waitingFrom ?? from, from)
            waitingReset = waitingReset || reset
            if !reset, let at = projectedAt, now - at < gap {
                guard !txQueued else { return }
                txQueued = true
                let left = (at + gap - now).components
                let delay = Double(left.seconds) + Double(left.attoseconds) / 1e18
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak chat] in
                    MainActor.assumeIsolated {
                        guard let self, let chat else { return }
                        self.txQueued = false
                        self.projectedAt = .now
                        self.projectWaiting(chat)
                    }
                }
                return
            }
            projectedAt = now
            return projectWaiting(chat)
        }
        if reset { projectWaiting(chat) }
        waitingFrom = min(waitingFrom ?? from, from)
        waitingReset = waitingReset || reset
        guard !waitingQueued else { return }
        waitingQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak chat] in
            MainActor.assumeIsolated {
                guard let self, let chat else { return }
                self.projectWaiting(chat)
            }
        }
    }

    func caughtUp() {
        if let chat { projectWaiting(chat) }
    }

    private func projectWaiting(_ chat: Chat) {
        waitingQueued = false
        guard let from = waitingFrom else { return }
        let reset = waitingReset
        (waitingFrom, waitingReset) = (nil, false)
        project(chat, from: from, reset: reset)
    }

    var commands: [SlashCommand] {
        let listed = chat.map(\.controls.commands).flatMap { $0.isEmpty ? nil : $0 } ?? record.commands ?? provider.commands
        return provider.commands.contains { $0.name == SlashCommand.rename.name } ? SlashCommand.withRename(listed) : listed
    }

    static let commandsKept = 200

    func sleep(final: Bool = false) {
        guard let chat else { return }
        let resting = idle && !final
        chat.dropQueued()
        projectWaiting(chat)
        let open = stored.filter { unwritten.contains($0.id) }
        if !open.isEmpty { write(open.map { LogLine(e: $0, files: storedFiles[$0.id]) }, reset: false) }
        unwritten = []
        if chat.isBusy { stream.add(.turnFinished(nil, .interrupted, duration: nil), by: nil) }
        for command in chat.commands.all where command.isLive { stream.add(.commandEnded(id: command.id, .ended, at: Date()), by: nil) }
        if !resting, !stream.isEmpty { stream.add(.exited(status: 0), by: nil) }
        stream.flush()
        chat.close(reason: final ? "ended" : "idle")
        self.chat = nil
        setStarted(false)
        serverGiven = nil
        if !txFollowed {
            (stored, index, storedTurns, storedFiles) = ([], [:], [:], [:])
            logRead = false
            try? log?.close()
            log = nil
        }
    }

    func noted(_ chat: Chat) {
        lastUsed = Date()
        var next = record
        next.session = chat.sessionId ?? next.session
        if next.session != nil { (next.forkFrom, next.forkAt) = (nil, nil) }
        if let pending = next.pendingTitle {
            next.title = pending
            if chat.status.name == pending, next.renamePending != true { next.pendingTitle = nil }
        } else {
            next.title = chat.status.name ?? next.title
        }
        next.mode = chat.controls.mode
        next.modeCeiling = chat.modeCeiling
        next.modeMost = chat.modeMost
        if chat.alwaysAllowed { next.alwaysAllowed = true }
        if provider.planToggle != nil { next.planMode = chat.controls.planMode }
        if chat.controls.fastKnown, chat.controls.currentModel?.supportsFastMode != false { next.fast = chat.controls.fastMode }
        var kept = HostMeta.controls(of: chat)
        kept.compacting = false
        next.controls = kept
        if !chat.controls.commands.isEmpty { next.commands = Array(chat.controls.commands.prefix(Self.commandsKept)) }
        if next != record {
            record = next
            try? saveRecord()
        }
    }

    func markClosed(at date: Date) {
        record.closed = true
        record.closedAt = date.timeIntervalSince1970
        try? saveRecord()
    }

    func markOpen() {
        record.closed = nil
        record.closedAt = nil
        record.openedAt = Date().timeIntervalSince1970
        try? saveRecord()
    }

    var openOrder: Double { record.openedAt ?? Double(record.created) }

    func keepArchiveAtEnd(_ on: Bool) {
        guard (record.archiveAtEnd == true) != on else { return }
        record.archiveAtEnd = on ? true : nil
        try? saveRecord()
    }

    var closedAt: Date { Date(timeIntervalSince1970: record.closedAt ?? Double(record.created)) }

    func remove() {
        stream.close()
        try? FileManager.default.removeItem(at: dir)
    }

    func setModel(_ id: String) {
        record.modelId = id
        stamp()
        record.controls?.modelId = id
        try? saveRecord()
    }

    func setTitle(_ title: String) {
        record.title = title
        record.pendingTitle = title.isEmpty ? nil : title
        if chat == nil, !title.isEmpty { record.renamePending = true }
        chat?.adoptName(title)
        try? saveRecord()
    }

    func rename(_ title: String) {
        setTitle(title)
        chat?.rename(title)
    }

    private func renameIfPending() {
        guard record.renamePending == true, let chat, let title = record.pendingTitle ?? record.title, !title.isEmpty else { return }
        record.renamePending = nil
        try? saveRecord()
        let backend = chat.connect()
        Task { [weak self] in
            do {
                try await backend.rename(title)
                guard let self, (self.record.pendingTitle ?? self.record.title) == title else { return }
                self.record.pendingTitle = nil
                self.record.title = title
                self.chat?.adoptName(title)
                try? self.saveRecord()
            } catch {
                guard let self, (self.record.pendingTitle ?? self.record.title) == title else { return }
                self.record.renamePending = true
                try? self.saveRecord()
            }
        }
    }

    private func own(_ event: ChatEvent) {
        switch event {
        case .notice(let text, _) where GuardLines.isStop(text): stream.add(event, by: nil)
        case .userMessage, .messageQueued, .notice, .connection, .earlierHistory, .replayed, .historyReplaced: return
        default: stream.add(event, by: nil)
        }
    }

    func noteRow(_ id: String, by: String?) {
        guard let by else { return }
        rowBy.removeAll { $0.id == id }
        rowBy.append((id, by))
        if rowBy.count > 64 { rowBy.removeFirst(rowBy.count - 64) }
    }

    private func returned(_ id: String?, _ text: String) -> Bool {
        if let id, sentBy[id] != nil || rowBy.contains(where: { $0.id == id }) { return true }
        giveBack(text)
        return true
    }

    private func giveBack(_ text: String) {
        guard !text.isEmpty else { return }
        let draft = record.draft ?? ""
        setDraft(draft.isEmpty ? text : text + "\n" + draft)
    }

    func noteRecent(at: Date, line: String?) {
        let ms = Int64((at.timeIntervalSince1970 * 1000).rounded())
        guard record.lastAt != ms || (line != nil && record.last != line) else { return }
        record.lastAt = ms
        if let line { record.last = line }
        try? saveRecord()
    }

    var lastLine: String? {
        if let live = chat?.transcriptView.entries {
            for entry in live.reversed() {
                switch entry.kind {
                case .user: return ChatMeta.lastLine(entry.text, mine: true)
                case .answer: if let line = ChatMeta.lastLine(entry.text, mine: false) { return line }
                default: continue
                }
            }
        }
        for entry in entries.reversed() {
            switch entry.kind {
            case .user: return ChatMeta.lastLine(entry.text ?? "", mine: true)
            case .answer: if let line = ChatMeta.lastLine(entry.text ?? "", mine: false) { return line }
            default: continue
            }
        }
        return nil
    }

    @discardableResult
    func setDraft(_ text: String) -> Bool {
        guard record.draft != (text.isEmpty ? nil : text) else { return false }
        record.draft = text.isEmpty ? nil : text
        record.draftRev = (record.draftRev ?? 0) + 1
        try? saveRecord()
        return true
    }

    @discardableResult
    func setDraftFiles(_ files: [DraftFile]) -> Bool {
        let shown = files.map(\.shown)
        guard (record.draftFiles ?? []) != shown else { return false }
        record.draftFiles = shown.isEmpty ? nil : shown
        record.draftRev = (record.draftRev ?? 0) + 1
        try? saveRecord()
        return true
    }

    func draftFile(_ ref: String) -> DraftFile? {
        guard let sha = DraftFile.sha(ofRef: ref) else { return nil }
        return record.draftFiles?.first { $0.sha256 == sha }
    }

    func markAlwaysAllowed() {
        record.alwaysAllowed = true
        chat?.alwaysAllowed = true
        try? saveRecord()
    }

    func setAutoCompact(_ point: Int?) {
        record.autoCompact = point ?? 0
        stamp()
        record.controls?.autoCompactAt = point
        chat?.setAutoCompact(point)
        try? saveRecord()
    }

    @discardableResult
    func setMoving(_ hold: MoveHold?, evenUnsaved: Bool = false) -> Bool {
        let was = record.moving
        record.moving = hold
        do {
            try saveRecord()
            return true
        } catch {
            if !evenUnsaved { record.moving = was }
            return false
        }
    }

    @discardableResult
    func setOwner(_ owner: ChatOwner?, adopted move: String? = nil) -> Bool {
        let was = (record.owner, record.adoptedMove)
        record.owner = owner
        if let move { record.adoptedMove = move }
        do {
            try saveRecord()
            return true
        } catch {
            (record.owner, record.adoptedMove) = was
            return false
        }
    }

    func handOver(to owner: ChatOwner) -> Bool {
        let kept = record
        record.owner = owner
        record.moving = nil
        do {
            try saveRecord()
            return true
        } catch {
            record = kept
            return false
        }
    }

    func adopted(session: String, transcript: String?, title: String?, modelId: String?, effort: String?, mode: String?) {
        record.session = session
        record.transcript = transcript
        (record.forkFrom, record.forkAt) = (nil, nil)
        if let title, !title.isEmpty { record.title = title }
        if let modelId {
            record.modelId = modelId
            record.controls?.modelId = modelId
        }
        if let effort {
            record.effort = effort
            record.controls?.effort = effort
        }
        if let mode { record.mode = mode }
        try? saveRecord()
    }

    func adoptedCopy(transcript: String?, line: String?) {
        record.transcript = transcript
        record.copied = line
        try? saveRecord()
    }

    func setTranscript(_ path: String?) {
        guard record.transcript != path else { return }
        record.transcript = path
        try? saveRecord()
    }

    func forgetLog() {
        try? log?.close()
        log = nil
        try? FileManager.default.removeItem(at: logURL)
        (stored, index, storedTurns) = ([], [:], [:])
        logRead = true
        expectingWake = false
    }

    func reshape(_ change: (inout ChatRecord) -> Void) { change(&record) }

    func setArchived(_ on: Bool) {
        record.archived = on ? true : nil
        try? saveRecord()
    }

    func setAccount(_ id: String?, stamp: Bool = true) {
        guard record.account != id else { return }
        record.account = id
        if stamp { self.stamp() }
        try? saveRecord()
    }

    func setEffort(_ level: String) {
        record.effort = level
        stamp()
        record.controls?.effort = level
        try? saveRecord()
    }

    func setFast(_ on: Bool) {
        record.fast = on
        record.controls?.fast = on
        chat?.launchFastMode = on
        stamp()
        try? saveRecord()
    }

    func setMode(_ id: String, raises: Bool = true) {
        guard raises else {
            record.mode = provider.held(id, under: modeCeiling, most: record.modeMost)
            try? saveRecord()
            return
        }
        record.mode = id
        if chat == nil, let ceiling = modeCeiling, provider.held(id, under: ceiling) != id {
            record.modeCeiling = provider.ceiling(picking: id)
            if let session = record.session { ModeCeilings.put(record.modeCeiling, for: session) }
        }
        if let most = record.modeMost, provider.held(id, under: nil, most: most) != id { record.modeMost = nil }
        try? saveRecord()
    }

    func setPlanMode(_ on: Bool) {
        guard provider.planToggle != nil else { return }
        record.planMode = on
        stamp()
        try? saveRecord()
    }

    func setOpener(_ opener: ArsenalOpener?) {
        guard opener != record.opener else { return }
        if opener == nil, record.opener != nil { openerGen = (openerGen ?? 0) + 1 }
        record.opener = opener
        try? saveRecord()
        chat?.opener = opener
    }

    func setOpener(_ opener: ArsenalOpener?, saw: Int?) -> Bool {
        if opener != nil, (saw ?? 0) < (openerGen ?? 0) {
            HostJournal.note("opener ignored", ["chat": id, "by": opener?.by, "reason": "taken over", "gen": "\(openerGen ?? 0)", "saw": "\(saw ?? 0)"])
            return false
        }
        setOpener(opener)
        return true
    }

    var isHelper: Bool { ArsenalHelpers.isHelper(record.opener) }

    func isHelper(of id: String) -> Bool { ArsenalHelpers.isHelper(record.opener, of: id) }

    func setPlanAllow(_ on: Bool) {
        record.planAllow = on
        record.controls?.planAllow = on
        stamp()
        try? saveRecord()
        chat?.setPlanAllow(on)
    }

    func stamp() { record.settingsAt = ChatSettings.ms(Date()) }

    var modeCeiling: Int? { chat?.modeCeiling ?? record.modeCeiling ?? record.session.flatMap(ModeCeilings.at) }

    package var settings: ChatSettings {
        let controls = HostMeta.controls(self)
        let live = chat?.controls
        return ChatSettings { setting, s in
            switch setting {
            case .modelId: s.modelId = controls.modelId ?? record.modelId
            case .effort: s.effort = controls.effort ?? record.effort
            case .context: (s.contextUsed, s.contextWindow) = (controls.contextUsed, controls.contextWindow)
            case .modeCeiling: s.modeCeiling = modeCeiling
            case .mode: s.mode = live?.mode ?? record.mode
            case .fast: s.fast = chat.flatMap { $0.launchFastMode ?? ($0.controls.fastKnown ? $0.controls.fastMode : nil) } ?? record.fast
            case .plan: s.plan = provider.planToggle != nil ? live?.planMode ?? record.planMode ?? false : nil
            case .planAllow: s.planAllow = live?.planAllow ?? record.planAllow ?? false
            case .autoCompact: s.autoCompact = record.autoCompact
            case .opener: break
            case .draft: s.draft = record.draft ?? ""
            case .login: s.login = record.provider == "claude" ? record.account ?? LinkAccount.main : nil
            case .reminder: s.reminder = record.reminder
            case .arsenal: s.arsenal = arsenal
            case .at: s.at = record.settingsAt
            case .changed: break
            }
        }
    }

    func keepReminder(_ reminder: LinkReminder?) { record.reminder = reminder }

    func setReminderSlot(_ reminder: LinkReminder?, gen: Int?) {
        record.reminder = reminder
        record.reminderGen = gen
    }

    func carry(_ settings: ChatSettings, draft: Bool = true) {
        for setting in ChatSettings.Setting.allCases {
            switch setting {
            case .modelId, .effort, .mode, .login, .arsenal:
                break
            case .context:
                guard chat == nil, let reading = settings.contextReading, let window = reading.window else { break }
                var kept =
                    record.controls
                    ?? LinkProtocol.ChatControls(
                        modelId: record.modelId, effort: record.effort, fast: nil, fastOffered: false, planAllow: false, contextPct: nil,
                        autoCompactAt: nil, compacting: false, remote: .off)
                (kept.contextUsed, kept.contextWindow, kept.contextPct) = (reading.used, window, min(100, reading.used * 100 / window))
                record.controls = kept
            case .modeCeiling:
                guard let ceiling = settings.modeCeiling else { break }
                record.modeCeiling = ceiling
                if let session = record.session { ModeCeilings.put(ceiling, for: session) }
                chat?.setModeCeiling(ceiling)
            case .fast:
                guard let fast = settings.fast else { break }
                record.fast = fast
                record.controls?.fast = fast
                chat?.launchFastMode = fast
            case .plan:
                if provider.planToggle != nil, let plan = settings.plan { record.planMode = plan }
            case .planAllow:
                guard let allow = settings.planAllow else { break }
                record.planAllow = allow
                record.controls?.planAllow = allow
                chat?.setPlanAllow(allow)
            case .autoCompact:
                guard let point = settings.autoCompact else { break }
                record.autoCompact = point
                record.controls?.autoCompactAt = point == 0 ? nil : point
                if let point = settings.point { chat?.setAutoCompact(point) }
            case .opener:
                guard let opener = settings.opener else { break }
                record.opener = opener
                chat?.opener = opener
            case .draft:
                guard draft, let text = settings.draft, record.draft != (text.isEmpty ? nil : text) else { break }
                record.draft = text.isEmpty ? nil : text
                record.draftRev = (record.draftRev ?? 0) + 1
            case .reminder:
                if let reminder = settings.reminder { record.reminder = reminder }
            case .at, .changed:
                break
            }
        }
        try? saveRecord()
    }

    private func project(_ chat: Chat, from: Int, reset: Bool) {
        readLogOnce()
        let log = chat.transcriptView.log
        if reset, expectingWake, !stored.isEmpty {
            expectingWake = false
            (wakeKept, wakeBase) = (stored.count, log.entries.count)
            return
        }
        expectingWake = false
        if reset { (wakeKept, wakeBase) = (nil, nil) }
        let base = min(wakeBase ?? 0, log.entries.count)
        let kept = min(wakeKept ?? 0, stored.count)
        let live = log.entries[base...]
        let reading = HostReading()
        let at = live.indices.dropFirst(reset ? 0 : max(0, min(from, log.entries.count) - base))
        let made = at.map { LinkProjection.entry(log.entries[$0], folder: folderURL, reading: reading) }
        var files: [String: [String]] = [:]
        for i in at where !log.entries[i].attachments.isEmpty {
            files[log.entries[i].id.uuidString] = log.entries[i].attachments.map { $0.url?.path ?? "" }
        }
        func line(_ e: LinkEntry) -> LogLine { LogLine(e: e, files: files[e.id]) }
        var lines: [LogLine] = []
        var upserts: [LinkEntry] = []
        var removed: [String] = []
        var order: [String]?
        if reset {
            (stored, index, storedFiles, unwritten) = ([], [:], files, [])
            for e in made { upsert(e) }
            upserts = made
            lines = [LogLine(reset: true)] + made.map(line)
        } else {
            let ids = live.map(\.id.uuidString)
            let current = Set(ids)
            removed = stored[kept...].map(\.id).filter { !current.contains($0) }
            if !removed.isEmpty {
                stored = Array(stored[..<kept]) + stored[kept...].filter { current.contains($0.id) }
                index = Dictionary(uniqueKeysWithValues: stored.enumerated().map { ($1.id, $0) })
            }
            for e in made where index[e.id].map({ stored[$0] != e }) ?? true {
                upsert(e)
                upserts.append(e)
                if let kept = files[e.id] { storedFiles[e.id] = kept }
                if e.done || ![.answer, .thinking, .plan].contains(e.kind) {
                    lines.append(line(e))
                    unwritten.remove(e.id)
                } else {
                    unwritten.insert(e.id)
                }
            }
            if stored[kept...].map(\.id) != ids {
                stored = Array(stored[..<kept]) + ids.compactMap { id in index[id].map { stored[$0] } }
                index = Dictionary(uniqueKeysWithValues: stored.enumerated().map { ($1.id, $0) })
                order = stored.map(\.id)
            }
        }
        var changedTurns: [LinkTurn] = []
        for id in Set(live.compactMap(\.turn)) {
            guard let turn = log.turns[id] else { continue }
            let made = LinkProjection.turn(turn)
            if made.finished, !turn.changes.isEmpty, keptChanges[id] != turn.changes.hashValue {
                keptChanges[id] = turn.changes.hashValue
                keepChanges(turn.changes, of: id)
            }
            if reset || storedTurns[id] != made {
                storedTurns[id] = made
                changedTurns.append(made)
                lines.append(LogLine(turn: made))
            }
        }
        guard reset || !upserts.isEmpty || !removed.isEmpty || !changedTurns.isEmpty || order != nil else { return }
        write(lines, reset: reset)
        changed?(self, upserts, removed, order, changedTurns, reset)
    }
}
