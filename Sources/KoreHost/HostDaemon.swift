import AgentTools
import Foundation
import KoreCore
import KoreNet
import KoreTrust
import LinkProtocol
import Tailnet
import src

@MainActor
package final class HostDaemon {
    package let paths: HostPaths
    package let services = HostServices()
    var offersDeflate = true
    var offersStandby = true
    package private(set) var config: HostConfig
    package var deviceName = String(ProcessInfo.processInfo.hostName.split(separator: ".").first ?? "box")
    var ownerName: String?
    package private(set) var chats: [HostChat] = []
    package private(set) var closedChats: [HostChat] = []
    package private(set) lazy var layoutStore = HostLayoutStore(state: paths.state, writer: Self.version)
    let boxReminders = BoxReminderClock()
    package private(set) lazy var askLedger = HostAskLedger(state: paths.state, now: { Int64(HostChat.now().timeIntervalSince1970 * 1000) })
    package private(set) lazy var lastWork: LastWorkFile = {
        let file = LastWorkFile(url: paths.state.appendingPathComponent("last-work.json"), home: HostPaths.home(sessionEnv).path)
        file.loadLater()
        return file
    }()
    private var edits: [String: EditPaths] = [:]
    private var listener: HostListener?
    private var lock: HostLock?
    private(set) var connections: [LinkClient] = []
    package private(set) lazy var deviceId: String? = (try? BoxIdentity.loadOrCreate(paths))?.device.uuidString.lowercased()
    var parkedSyncs: [String: SyncWatch] = [:]
    private var syncHashes: [String: SyncHashCache] = [:]
    func hashes(_ folder: String) -> SyncHashCache {
        if let known = syncHashes[folder] { return known }
        let made = SyncHashCache()
        syncHashes[folder] = made
        return made
    }
    var keyChangesTold: Set<String> = []
    let epoch = UUID().uuidString.lowercased()
    var revs = HostRevs()
    var linkedControl: [String: GrantControl] = [:]
    var idleAfter: TimeInterval = 600
    var sendsTaken = TakenSends()
    var maxRunning = 3
    var idleStops: [String: DispatchWorkItem] = [:]
    var heldWakes: [String: DispatchWorkItem] = [:]
    var movesPlacing: Set<String> = []
    private var signIns: [String: SignInHandle] = [:]
    package private(set) var ghSignedIn = false
    var arsenalSwitch = HostSwitch()
    private var ghRead: Date?
    package private(set) var installed: [String: Bool] = [:]
    private var sentMeta: [String: (lower: ChatMeta, any: ChatMeta)] = [:]
    private var ghLogin: Process?
    package private(set) var clis: [CLIState] = []
    var blobs: [String: URL] = [:]
    var agentListener: HostListener?
    // Identify the caller by process ancestry, never by a claimed pass: any same-user process can read a pass.
    package var callerChat: @MainActor (_ pid: Int32, _ ask: BoxToolAsk) -> String? = { pid, _ in HostDaemon.chatByAncestry(pid) }
    var askers: [ObjectIdentifier: (socket: HostSocket, asked: Bool)] = [:]
    var toolCalls: [String: HostToolCall] = [:]
    var toolSerial = 0
    let boxArsenal = HostArsenal()
    package var pastSessions: @Sendable (_ provider: ProviderDescriptor, _ folder: URL) async -> [SessionSummary]? = { provider, folder in
        await provider.sessions(folder)
    }
    var historyKept: HostHistoryKept?
    package var pastPage: @Sendable (_ provider: ProviderDescriptor, _ id: String, _ folder: URL) async -> PastPage? = { provider, id, folder in
        await provider.pastPage(id, folder)
    }
    var readingPast: Set<String> = []
    var pastFailed: [String: Date] = [:]
    var pastRetry: TimeInterval = 600
    var mcpCommand = URL(fileURLWithPath: HostService.executable())
    package static let version = HostVersion.string
    var chatsNoted: [Int]?
    var updating: (id: String, client: LinkClient)?
    var receiving: UpdateReceive?
    var droppingBuild = false
    var updateAsset = HostUpdate(target: URL(fileURLWithPath: "/")).asset
    var updateInbox = FileManager.default.temporaryDirectory.appendingPathComponent("kore-host-update-in", isDirectory: true)
    var updateSpawn: (_ arguments: [String], _ out: URL) -> pid_t? = { HostDaemon.spawnDetached(HostService.executable(), $0, out: $1) }
    var installing = false
    package var jobRun: HostJobs.Run = HostJobs.process
    let terminals = HostTerminals()
    let git = HostGit()
    package var filesTrash: HostFiles.Trash?
    package var sessionEnv = ProcessInfo.processInfo.environment
    var moveClients: [String: ObjectIdentifier] = [:]
    var adoptedMoves: [(moveId: String, result: MoveResult)] = [], releasedMoves: [(moveId: String, grant: String, result: MoveResult)] = []
    package var stagingGrace: TimeInterval = 600
    let attention = HostAttention()
    package var now: () -> Date = { Date() }
    var rateLimits: [String: HostLimits] = [:]
    package let devices: DeviceStore
    package lazy var pipes = HostPipes(home: HostPaths.home().path)
    package private(set) var net: HostNet?
    package var makeTailnet: () -> (any Tailnet)? = { nil }
    lazy var boxTailnet: BoxTailnet? = KoreLog.isTestProcess ? nil : BoxTailnet.standard(paths)
    var koreTailnet: (alive: @Sendable () -> Bool, stop: @Sendable () -> Void)?
    private var choosingTailnet = false
    var tailnetChoices = 0
    lazy var ownRecord: BoxOwnRecord? = BoxOwnRecord.read(paths)
    var installedNodeKey: String?
    var ownExpiryTimer: DispatchWorkItem?
    var ownStandby: (@Sendable () -> Void)?
    var ownStandbyWatch: Task<Void, Never>?
    var ownPreparing = false
    nonisolated(unsafe) package static var tailnetChosen: ((String) -> Void)?
    package var netPort = NetListener.configured()
    package private(set) lazy var usage = UsageLedger(url: paths.usageLedger, now: { [weak self] in self?.now() ?? Date() })
    package lazy var accounts: HostAccounts = {
        let made = HostAccounts(home: HostPaths.home(sessionEnv), environment: sessionEnv, state: paths.state)
        let state = paths.state
        made.paused = { HostLoginMoves.isPaused($0, state: state) }
        return made
    }()
    package var codexHome: URL {
        if let dir = sessionEnv["CODEX_HOME"], !dir.isEmpty { return URL(fileURLWithPath: dir, isDirectory: true) }
        return HostPaths.home(sessionEnv).appendingPathComponent(".codex", isDirectory: true)
    }

    package private(set) lazy var planUsage: HostPlanUsage = makePlanUsage()

    private func makePlanUsage() -> HostPlanUsage {
        let state = paths.state
        let made = HostPlanUsage(read: { [weak self] cli, login in
            guard let self else { throw UsageUnavailable() }
            switch cli {
            case "claude": return try await self.accounts.usage(login)
            case "codex":
                guard login == LinkAccount.main else { throw HostAccounts.Failure.gone(login) }
                if HostLoginMoves.isPaused(HostLoginMoves.codexKey, state: state) { throw HostAccounts.Failure.codexMoving }
                return try await self.codexUsage()
            default: throw UsageUnavailable()
            }
        })
        made.logins = { [weak self] cli in
            guard let self, self.installed[cli] == true || self.clis.contains(where: { $0.provider == cli }) else { return [] }
            return cli == "claude" ? self.accounts.ids() : [LinkAccount.main]
        }
        made.changed = { [weak self] in self?.pushClis() }
        made.now = { [weak self] in self?.now() ?? Date() }
        return made
    }

    package var codexUsage: @Sendable () async throws -> PlanReading = HostDaemon.codexReading
    nonisolated static func codexReading() async throws -> PlanReading { try await PlanUsage.codex() }

    var linkClis: [CLIState] { planUsage.carried(clis) }

    package lazy var loginMoves: HostLoginMoves = {
        let moves = HostLoginMoves(accounts: accounts, state: paths.state, codexHome: codexHome)
        moves.chatsOn = { [weak self] login in
            self?.chats.filter { $0.cliRunning && $0.record.provider == "claude" && ($0.record.account ?? LinkAccount.main) == login }.count ?? 0
        }
        moves.codexChats = { [weak self] in self?.chats.filter { $0.cliRunning && $0.record.provider == "codex" }.count ?? 0 }
        return moves
    }()

    package static func dropInheritedAgentCredentials() { KoreReach.dropInheritedAgentCredentials() }

    package init(paths: HostPaths) {
        self.paths = paths
        Chat.cardAnswered = { chat, card, what, by in HostJournal.note("arsenal card answered", ["chat": chat, "card": card, "what": what, "by": by]) }
        Chat.heldLetIn = { chat, by, messages in HostJournal.note("arsenal held let in", ["chat": chat, "by": by, "messages": "\(messages)"]) }
        keyChangesTold = Set(HostRekeys.read(paths).map(HostRekeys.told))
        devices = DeviceStore(paths: paths)
        ownerName = Self.keptName(paths)
        if let ownerName { deviceName = ownerName }
        config = HostConfig.load(paths.config)
        services.folderTrust = Self.folderTrust(paths, config)
        services.onEvent = { [weak self] chat, event in self?.noted(chat, event) }
        services.onAlwaysKept = { [weak self] chat in self?.alwaysKept(chat) }
        services.onTierNote = { [weak self] chat in self?.tierNote(chat) }
        services.agentRulesHome = paths.state
        services.onAgentRulesChanged = { [weak self] chat in self?.agentRulesChanged(chat) }
        services.onModels = { [weak self] cli, models in self?.listed(cli, models) }
        services.onPlanWindows = { [weak self] cli, snapshot in
            guard let self else { return }
            self.planUsage.take(cli, snapshot: snapshot)
            if let snapshot {
                let account = cli == "codex" ? self.planUsage.account(cli, login: LinkAccount.main) : snapshot.account
                let chat = cli == "claude" ? snapshot.chat.flatMap { said in self.chats.first { $0.id == said || $0.chat?.sessionId == said || $0.record.session == said }?.id } : nil
                self.usage.appendPlan(provider: cli, account: account, chat: chat, snapshot)
            }
        }
        services.server = { [weak self] chat in self?.server(for: chat) }
        services.onTranscript = { [weak self] chat in self?.chats.first { $0.chat === chat }?.attach(chat, replaced: true) }
        services.onRollback = { [weak self] chat, events, more in
            self?.chats.first { $0.chat === chat }?.stream.restart(with: [.replayed(events), .earlierHistory(more)])
        }
        services.accountEnvironment = { [weak self] id in try self?.accounts.environment(id) ?? [:] }
        let state = paths.state
        services.codexEnvironment = {
            if HostLoginMoves.isPaused(HostLoginMoves.codexKey, state: state) { throw HostAccounts.Failure.codexMoving }
            return [:]
        }
        if let data = try? Data(contentsOf: paths.models), let kept = try? JSONDecoder().decode([CLIState].self, from: data) { clis = kept }
        arsenalSwitch = HostSwitch.load(paths)
        let note = paths.state.appendingPathComponent("instructions.md")
        try? HostPaths.privateFile(Data(HostServices.instructions(host: ProcessInfo.processInfo.hostName).utf8), to: note)
        services.instructions = note
        let dirs = (try? FileManager.default.contentsOfDirectory(at: paths.chats, includingPropertiesForKeys: nil)) ?? []
        let all = dirs.compactMap(HostChat.load).sorted { $0.record.created < $1.record.created }
        chats = all.filter { $0.record.closed != true }.sorted { $0.openOrder < $1.openOrder }
        closedChats = all.filter { $0.record.closed == true }
        for chat in chats { watch(chat) }
        boxArsenal.archiveAtEnd = Set(chats.filter { $0.record.archiveAtEnd == true }.map(\.id))
        for chat in chats { chat.endArsenalOnTime() }
        for chat in all { chat.settleAfterCrash() }
        for chat in all { chat.sidesOf = { [weak self] in self?.sides } }
        loadLayout(all)
        terminals.ran = { [weak self] folder in self?.git.touched(folder) }
        sweepStaging()
    }

    package func start() throws {
        try paths.needRuntime()
        lock = try HostLock(paths.lock)
        try? HostPaths.privateFile(Data("\(getpid())\n".utf8), to: paths.pid)
        HostResourceGuard.start(daemon: self)
        Self.startHeld?()
        try HostPaths.privateFolder(paths.state)
        sides = HostSides(state: paths.state).swept { [weak self] in self?.expireSides() }
        resetAskedSides()
        expireSides()
        homeSides()
        listener = try HostListener(path: paths.socket) { [weak self] socket in self?.accepted(socket) }
        openAgentSocket()
        startNet()
        sweepUploads()
        findCLIs()
        finishCutover()
        HostJournal.note("start", ["version": Self.version, "link": HostVersion.link, "pid": "\(getpid())", "chats": "\(chats.count)"])
        dropRevokedBuild()
    }

    // systemd sets INVOCATION_ID; with Restart=always a SIGTERM there means the daemon comes straight back.
    package static func restarting(_ paths: HostPaths, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let marked = (try? FileManager.default.removeItem(at: paths.restarting)) != nil
        return marked || environment["INVOCATION_ID"] != nil
    }

    package func stop(restarting: Bool = false) {
        ownRestart?.cancel()
        if !edits.isEmpty { lastWork.flush() }
        ownRestart = nil
        let told = connections.count
        for connection in connections { connection.end(restarting ? .restart : .quit) }
        for watch in parkedSyncs.values { watch.stop() }
        parkedSyncs = [:]
        net?.stop()
        net = nil
        tailnetChoices += 1
        stopKoreTailnet(wait: true)
        terminals.stopAll()
        for chat in chats { chat.sleep(final: true) }
        guard let lock else { return }
        listener?.stop()
        agentListener?.stop()
        try? FileManager.default.removeItem(at: paths.pid)
        lock.release()
        self.lock = nil
        HostJournal.note("stop", ["restart": restarting ? "yes" : "no", "told": "\(told)", "ending": "\(lastSettle.ending)", "settled_ms": "\(Int(lastSettle.waited / .milliseconds(1)))"])
    }

    static func folderTrust(_ paths: HostPaths, _ config: HostConfig) -> FolderTrust {
        let trust = FolderTrust(file: paths.state.appendingPathComponent("folder-trust.json"), undecided: .restricted)
        if config.unreadable == nil { trust.seed(config.folders.map { URL(fileURLWithPath: $0) }) }
        return trust
    }

    package var folders: [LinkMessage.Folder] {
        config.folders.map { .init(windowId: Self.windowID($0), path: $0, missing: HostConfig.missing($0) ? true : nil) }
    }

    package static func windowID(_ folder: String) -> String { StableID.of(folder, prefix: "w_") }

    func folder(windowId: String) -> String? { config.folders.first { Self.windowID($0) == windowId } }

    static func standard(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }

    func serves(_ path: String) -> Bool {
        config.folders.contains { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }

    func addFolder(_ path: String) -> String? {
        guard let standard = HostConfig.normalised(path), !HostConfig.missing(standard) else { return nil }
        if !config.folders.contains(standard) {
            config.folders.append(standard)
            do { try config.save(paths.config) } catch { HostJournal.note("folder not saved", ["path": standard, "reason": "\(error)"]) }
            broadcastWindows()
        }
        return standard
    }

    package func newChat(
        folder: String, provider: String, modelId: String?, fork: (from: String, at: String)? = nil, title: String? = nil, mode: String? = nil,
        effort: String? = nil, session: String? = nil, settings: ChatSettings? = nil, adopting: Bool = false, shape: ((inout ChatRecord) -> Void)? = nil
    ) -> HostChat? {
        guard adopting || sides?.refusal(Self.standard(folder)) == nil else { return nil }
        let login = carried(login: settings?.login, provider: provider, fallback: provider == "claude" ? accounts.folderDefault(folder) : nil)
        guard config.folders.contains(folder), !HostConfig.missing(folder), Registry.provider(provider) != nil,
            let chat = try? HostChat.create(
                provider: provider, folder: folder, modelId: modelId, in: paths.chats, fork: fork, title: title, mode: mode, effort: effort,
                session: session, account: login.account, shape: shape)
        else { return nil }
        var notes = [login.note].compactMap { $0 }
        if let settings {
            chat.carry(settings)
            let tier = carried(tier: settings.arsenal)
            chat.arsenal = tier.tier
            if let note = tier.note { notes.append(note) }
        }
        chat.carriedNote = notes.isEmpty ? nil : notes.joined(separator: " · ")
        setClosed(folder, false, broadcast: false)
        chats.append(chat)
        watch(chat)
        broadcast(windows: true, chats: [chat])
        return chat
    }

    package func chat(_ id: String) -> HostChat? { chats.first { $0.id == id } }

    func carried(login: String?, provider: String, fallback: String?) -> (account: String?, note: String?) {
        guard provider == "claude", let login else { return (fallback, nil) }
        if accounts.exists(login) { return (login == LinkAccount.main ? nil : login, nil) }
        return (fallback, "\(login) isn't signed in here · on \(fallback ?? LinkAccount.main)")
    }

    func carried(tier: String?) -> (tier: String?, note: String?) {
        let kept = ChatSettings.cap(tier, to: BoxTools.tiers)
        guard let tier, kept != tier else { return (kept, nil) }
        return (kept, "Arsenal \(ChatSettings.tierName(tier)) isn't on this box · \(kept.map(ChatSettings.tierName) ?? "off")")
    }

    func offers(model: String, _ provider: String) -> Bool {
        guard LinkPolicy.plainID(model) else { return false }
        guard let listed = clis.first(where: { $0.provider == provider })?.models, !listed.isEmpty else { return true }
        return listed.contains { $0.id == model }
    }

    func offers(effort: String, _ provider: String) -> Bool {
        guard LinkPolicy.plainID(effort) else { return false }
        guard let scale = clis.first(where: { $0.provider == provider })?.effortScale, !scale.isEmpty else { return true }
        return scale.contains(effort)
    }

    func close(_ hc: HostChat, prune: Bool = true) {
        if let session = hc.chat?.sessionId ?? hc.record.session { FileHistory.drop(session) }
        sleep(hc, final: true)
        hc.markClosed(at: Date())
        hc.stream.close()
        edits[hc.id] = nil
        chats.removeAll { $0 === hc }
        closedChats.append(hc)
        asksGone(hc.id)
        if prune { pruneClosed() }
        noteAttention([hc])
        let rev = revs.note(removed: [hc.id], windows: true)
        for connection in connections where connection.proven && connection.takesPushes() {
            connection.send(.delta(rev: connection.sent(rev), windows: windows, chats: nil, removed: [hc.id]))
        }
        arsenalNoted(hc)
    }

    func pruneClosed() {
        let month = Date().addingTimeInterval(-30 * 86400)
        while let oldest = closedChats.first, closedChats.count > Self.keptClosed || oldest.closedAt < month {
            closedChats.removeFirst()
            letGo(oldest.id)
            oldest.remove()
            lastWork.forget(chat: oldest.id, cli: oldest.record.provider)
        }
    }

    private func noteEdits(_ hc: HostChat, _ event: ChatEvent) {
        var watch = edits[hc.id] ?? EditPaths()
        let files = watch.edited(event)
        edits[hc.id] = watch
        lastWork.note(files, chat: hc.id, cli: hc.record.provider, folder: hc.record.folder)
    }

    func lastWorkSeen(_ folder: String) -> LastWorkSeen? {
        guard let entry = lastWork.entry(folder),
              let hc = chats.first(where: { $0.id == entry.chat }) ?? closedChats.first(where: { $0.id == entry.chat })
        else { return nil }
        return LastWorkSeen(chat: entry.chat, cli: entry.cli, title: hc.title, at: entry.at)
    }

    static let keptClosed = 50

    private var goneIds = Set<String>()

    func missing(_ id: String) -> (code: ResultCode, message: String) {
        if goneIds.contains(id) || closedChats.contains(where: { $0.id == id }) { return (.goneChat, "That chat isn't on the box any more.") }
        return (.unknownRef, "This box doesn't know that chat.")
    }

    private func letGo(_ id: String) {
        if goneIds.count >= 4096 { goneIds.removeAll() }
        goneIds.insert(id)
    }

    func forget(_ hc: HostChat) {
        if chats.contains(where: { $0 === hc }) { close(hc) }
        closedChats.removeAll { $0 === hc }
        letGo(hc.id)
        hc.remove()
        lastWork.forget(chat: hc.id, cli: hc.record.provider)
    }

    func reopen(_ id: String) -> HostChat? {
        guard let at = closedChats.firstIndex(where: { $0.id == id }) else { return nil }
        let hc = closedChats.remove(at: at)
        hc.markOpen()
        setClosed(hc.record.folder, false, broadcast: false)
        chats.append(hc)
        watch(hc)
        broadcast(windows: true, chats: [hc])
        return hc
    }

    func closedHistory(windowId: String, query: String?) -> [HistorySession] {
        guard let folder = folder(windowId: windowId) else { return [] }
        let words = query?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return closedChats.reversed().filter { $0.record.folder == folder && (words.isEmpty || $0.title.lowercased().contains(words)) }.map {
            HistorySession(
                id: $0.id, provider: $0.record.provider, title: $0.title, updatedAt: Int64($0.closedAt.timeIntervalSince1970 * 1000),
                archived: false, open: false)
        }
    }

    private func watch(_ chat: HostChat) {
        chat.sidesOf = { [weak self] in self?.sides }
        chat.changed = { [weak self] hc, upserts, removed, order, turns, reset in
            self?.transcriptChanged(hc, upserts: upserts, removed: removed, order: order, turns: turns, reset: reset)
        }
        chat.stream.flushed = { [weak self, weak chat] items, reset in
            guard let self, let chat else { return }
            self.streamed(chat, items, reset: reset)
        }
        chat.pace = { [weak self, weak chat] in
            guard let self, let chat else { return .slow }
            return self.pace(chat)
        }
        chat.stream.perSecond = { [weak chat] in chat?.pace().perSecond ?? LinkPace.slow.perSecond }
        chat.stream.senderOf = { [weak chat] id in MainActor.assumeIsolated { chat?.chat?.arsenalRecord.sender(for: id) } }
        chat.heldChanged = { [weak self] hc in self?.broadcast(chats: [hc]) }
        chat.tierChanged = { [weak self] hc in
            guard let self else { return }
            if tier(hc) != .off { reportsBack(hc) }
            guard AgentRules.lapse(byChat: hc.id, tier: hc.record.arsenal, home: paths.state) else { return }
            broadcast(chats: chats)
        }
        chat.agentRulesHome = paths.state
        chat.rulesChanged = { [weak self] hc in
            if let live = hc.chat { self?.agentRulesChanged(live) }
            self?.broadcast(chats: self?.chats ?? [])
        }
    }

    func alwaysKept(_ chat: Chat) {
        for hc in chats where hc.record.alwaysAllowed != true && hc.record.provider == "claude" && hc.chat !== chat {
            guard URL(fileURLWithPath: hc.record.folder).standardizedFileURL.path == chat.folder.standardizedFileURL.path,
                chat.providerID == "claude"
            else { continue }
            hc.markAlwaysAllowed()
        }
    }

    func agentRulesChanged(_ chat: Chat) {
        let folder = chat.folder.standardizedFileURL.path
        for hc in chats where hc.record.provider == "claude" && URL(fileURLWithPath: hc.record.folder).standardizedFileURL.path == folder {
            hc.chat?.agentRulesChanged()
        }
    }

    package func live(_ hc: HostChat) -> Chat? {
        if let chat = hc.chat { return chat }
        guard hc.ownedHere else { return nil }
        let running = chats.filter(\.cliRunning)
        if running.count >= maxRunning {
            guard let quiet = running.filter(\.idle).min(by: { $0.lastUsed < $1.lastUsed }) else { return nil }
            sleep(quiet)
        }
        HostJournal.note("cli start", ["chat": hc.id, "cli": hc.record.provider])
        let chat = hc.live(services: services)
        chat.automatic = !drivenByFull(hc)
        boxArsenal.chatIds[chat.id] = hc.id
        if boxArsenal.chatIds.count > 512 {
            let kept = Set((chats + closedChats).map(\.id))
            boxArsenal.chatIds = boxArsenal.chatIds.filter { kept.contains($0.value) }
        }
        chat.reportHandoff = { [weak self] to, from, report in self?.reportArrived(to, report, key: from.arsenalReportKey) }
        chat.reportHold = { [weak self] key, report in self?.reportHeld(key, report) }
        chat.takesReports = { [weak self, weak hc] in hc.map { self?.tier($0) != .off } ?? false }
        chat.senderLookup = { [weak self] key in self?.senderChat(key) }
        chat.rolledBackHere = { [weak self, weak hc] cut in
            guard let self, let hc else { return }
            self.asksCancelled(asker: hc.id, turns: cut)
        }
        return chat
    }

    func reportArrived(_ to: UUID, _ report: MessageSender, key: String? = nil) {
        guard let id = boxArsenal.chatIds[to], let hc = chat(id) ?? closedChats.first(where: { $0.id == id }) else {
            if let key { reportHeld(key, report) }
            return
        }
        hold(hc, report)
    }

    func reportHeld(_ key: String, _ report: MessageSender) {
        let named: (HostChat) -> Bool = { $0.id == key || $0.record.session == key }
        guard let hc = chats.first(where: named) ?? closedChats.last(where: named) else { return }
        hold(hc, report)
    }

    private func hold(_ hc: HostChat, _ report: MessageSender) {
        let open = chat(hc.id) != nil
        if open, tier(hc) != .off, let sender = live(hc) { return sender.arsenalQueueReport(report) }
        if open, let sender = hc.chat ?? live(hc) {
            sender.arsenalHoldReport(report)
            return broadcast(chats: [hc])
        }
        if let live = hc.chat { return live.arsenalHoldReport(report) }
        if let key = hc.record.session { Chat.arsenalHoldReport(report, recordKey: key) }
    }

    func reportsBack(_ hc: HostChat) {
        if let live = hc.chat { return live.arsenalReportsBack() }
        guard let key = hc.record.session, ArsenalRecords.read(key)?.pending.isEmpty == false else { return }
        live(hc)?.arsenalReportsBack()
    }

    func senderChat(_ key: String) -> Chat? {
        guard let hc = chats.first(where: { $0.chat?.arsenalSenderKey == key || $0.id == key || $0.record.session == key }) else { return nil }
        return live(hc)
    }

    package func sleep(_ hc: HostChat, final: Bool = false) {
        idleStops.removeValue(forKey: hc.id)?.cancel()
        if hc.cliRunning { HostJournal.note("cli stop", ["chat": hc.id, "cli": hc.record.provider]) }
        let heldUntil = final ? nil : hc.chat.flatMap { $0.heldCount > 0 ? $0.limitReset?.at : nil }
        hc.sleep(final: final)
        if let heldUntil { wakeForHeld(hc, at: heldUntil) }
        idleStops.removeValue(forKey: hc.id)?.cancel()
        broadcast(chats: [hc])
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { HostMemory.releaseSoon() } }
    }

    private func noted(_ chat: Chat, _ event: ChatEvent) {
        guard let hc = chats.first(where: { $0.chat === chat }) else { return }
        streamRow(hc, event)
        archiveAtTurnEnd(hc, event)
        if case .requestUsage(let spent) = event {
            let login = hc.record.provider == "claude" ? hc.record.account ?? LinkAccount.main : LinkAccount.main
            usage.append(chat: hc.id, provider: hc.record.provider, spent, account: planUsage.account(hc.record.provider, login: login))
        }
        switch event {
        case .userMessage(let text, _, _): hc.noteRecent(at: now(), line: ChatMeta.lastLine(text, mine: true))
        case .turnStarted: hc.noteRecent(at: now(), line: nil)
        case .turnFinished: hc.noteRecent(at: now(), line: hc.lastLine)
        default: break
        }
        if case .turnFinished(let turn, let outcome, _) = event {
            git.touched(hc.record.folder)
            if let ended = attention.turnEnded(hc, turn: turn, outcome: outcome, at: now()) { sendAttention([ended]) }
        }
        if EditPaths.matters(event) { noteEdits(hc, event) }
        hc.noted(chat)
        arsenalNoted(hc)
        armIdle(hc)
        broadcast(chats: [hc])
    }

    private func listed(_ cli: String, _ models: [ModelOption]) {
        guard !models.isEmpty else { return }
        let made = HostMeta.cli(cli, models)
        guard clis.first(where: { $0.provider == cli }) != made else { return }
        clis.removeAll { $0.provider == cli }
        clis.append(made)
        clis.sort { $0.provider < $1.provider }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(clis) { try? HostPaths.privateFile(data, to: paths.models) }
        pushClis()
    }

    private func pushClis() {
        let carried = linkClis
        let hash = LinkExtras.hash(carried)
        let rev = revs.note(extras: true)
        for connection in connections where connection.proven && (connection.control ?? .watch) >= .act && connection.takesPushes() {
            connection.send(.delta(rev: connection.sent(rev), windows: nil, chats: nil, removed: nil, extras: LinkExtras(clis: carried, clisHash: hash)))
        }
    }

    var provenClients: [LinkClient] { connections.filter(\.proven) }

    func pace(_ hc: HostChat) -> LinkPace {
        provenClients.filter { $0.streams(hc.id) || $0.follows(hc.id) }.map(\.pace).max() ?? .slow
    }

    var fullClients: [LinkClient] { connections.filter { $0.proven && $0.control == .full && $0.routes } }

    private func accepted(_ socket: HostSocket) {
        let connection = LinkClient(socket: socket, host: self)
        connections.append(connection)
        connection.begin()
    }

    package func accepted(_ wire: any LinkWire, device: DeviceRecord, peer: VerifiedPeer, route: Binding.Route) {
        let connection = LinkClient(wire: wire, host: self, device: device, peer: peer, route: route)
        connections.append(connection)
        connection.begin()
        if route == .tailnet, net?.userspace == false, ownRecord?.own.signedIn == true { net?.rebind() }
    }

    private func startNet() {
        if net == nil, let identity = try? BoxIdentity.loadOrCreate(paths) {
            let net = HostNet(host: self, identity: identity)
            self.net = net
            net.start()
        }
        guard config.netOn, let net, net.tailnet == nil else { return }
        if let tailnet = makeTailnet() {
            net.port = netPort
            net.join(tailnet)
            HostJournal.note("korenet on")
            return
        }
        guard let box = boxTailnet, !choosingTailnet else { return }
        box.exits.listen { [weak self] how in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ownHelperExited(how) } }
        }
        choosingTailnet = true
        tailnetChoices += 1
        let mine = tailnetChoices
        net.choosing()
        let standby = takeOwnStandby()
        let stopping = koreStopping
        let counting = HostNet.counting
        counting(true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { DispatchQueue.main.async { counting(false) } }
            // Kore's own standby node must stop first: both tailnet nodes share one state folder.
            stopping.wait()
            standby?()
            let pick = box.choose()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else {
                        if case .kore(_, _, let stop, _) = pick { stop() }
                        return
                    }
                    self.choosingTailnet = false
                    guard mine == self.tailnetChoices, self.config.netOn, let net = self.net, net.tailnet == nil else {
                        if case .kore(_, _, let stop, _) = pick { DispatchQueue.global(qos: .utility).async { stop() } }
                        if self.config.netOn, self.net?.tailnet == nil { self.startNet() }
                        return
                    }
                    self.chose(pick, net)
                }
            }
        }
    }

    private func chose(_ pick: BoxTailnet.Pick, _ net: HostNet) {
        net.port = netPort
        if let read = BoxOwnRecord.read(paths), read != ownRecord {
            ownRecord = read
            netNodeChanged()
        }
        armOwnExpiry()
        switch pick {
        case .installed(let tailnet, let choice):
            net.join(tailnet, choice: choice)
            HostJournal.note("korenet on", ["tailnet": "tailscale", "choice": "\(choice)"])
            Self.tailnetChosen?("installed")
            if choice == .installed { prepareOwn() }
        case .kore(let tailnet, let alive, let stop, let beside):
            koreTailnet = (alive, stop)
            net.join(tailnet, userspace: true)
            HostJournal.note("korenet on", ["tailnet": "kore", "beside": beside == nil ? "no" : "tailscale"])
            Self.tailnetChosen?("kore")
            if let box = boxTailnet, !box.forced { watchBeside(box, beside) }
        case .unavailable(let why):
            net.unavailable(why)
            HostJournal.note("korenet tailnet unavailable", ["reason": why])
            Self.tailnetChosen?("unavailable")
        }
    }

    private var besideWatch: TailscaleBesideWatch?
    var besideWait: @Sendable (Int) -> TimeInterval = TailscaleBesideWatch.wait

    private func watchBeside(_ box: BoxTailnet, _ local: (any Tailnet)?) {
        besideWatch?.stop()
        let watch = TailscaleBesideWatch(installed: box.installed, after: besideWait, appears: box.appears) { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.chooseTailnetAgain("tailscale up again") } }
        }
        besideWatch = watch
        watch.start(local)
    }

    @discardableResult
    func installedTailscaleWentDown() -> Bool {
        guard let box = boxTailnet, box.helper() != nil, !box.forced, config.netOn, net?.tailnet != nil else { return false }
        chooseTailnetAgain("tailscale went down")
        return true
    }

    private func chooseTailnetAgain(_ why: String) {
        guard config.netOn, let net, net.tailnet != nil else { return }
        HostJournal.note("korenet choose again", ["why": why])
        besideWatch?.stop()
        besideWatch = nil
        let told = connections.filter { $0.route == .tailnet && $0.peer != nil }
        for connection in told { connection.end(.restart) }
        net.leave()
        stopKoreTailnet()
        startNet()
    }

    var ownRestartWaits: [TimeInterval] = [1, 2, 5, 10, 30, 60]
    private var ownRestarts = 0
    private var ownRestartedAt: Date?
    private var ownRestart: DispatchWorkItem?

    func ownHelperExited(_ how: String) {
        HostJournal.note("korenet own helper exited", ["how": how])
        ownTailnetEnded()
    }

    func ownTailnetEnded(lookedAgain: Bool = false) {
        guard config.netOn, let net, net.tailnet != nil, net.userspace, let kore = koreTailnet else { return }
        if kore.alive() {
            if !lookedAgain {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    MainActor.assumeIsolated { self?.ownTailnetEnded(lookedAgain: true) }
                }
            }
            return
        }
        if let at = ownRestartedAt, Date().timeIntervalSince(at) > 300 { ownRestarts = 0 }
        let wait = ownRestartWaits[min(ownRestarts, ownRestartWaits.count - 1)]
        ownRestarts += 1
        ownRestartedAt = Date()
        HostJournal.note("korenet own ended", ["restart": "\(ownRestarts)", "in": "\(Int(wait.rounded(.up)))s"])
        for connection in connections where connection.route == .tailnet && connection.peer != nil { connection.end(.restart) }
        net.leave()
        stopKoreTailnet()
        ownRestart?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.ownRestart = nil
                guard self.config.netOn, self.net?.tailnet == nil else { return }
                HostJournal.note("korenet own restarting", ["restart": "\(self.ownRestarts)"])
                self.startNet()
            }
        }
        ownRestart = item
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
    }

    let koreStopping = DispatchGroup()
    private var lastSettle: (ending: Int, waited: Duration) = (0, .zero)

    private func stopKoreTailnet(wait: Bool = false) {
        guard let kore = koreTailnet else { return }
        koreTailnet = nil
        if wait {
            lastSettle = SocketEnd.settle()
            kore.stop()
            Self.tailnetChosen?("stopped")
        } else {
            let stopping = koreStopping
            stopping.enter()
            DispatchQueue.global(qos: .utility).async {
                SocketEnd.settle()
                kore.stop()
                Self.tailnetChosen?("stopped")
                stopping.leave()
            }
        }
    }

    private func stopNet() {
        tailnetChoices += 1
        ownRestart?.cancel()
        ownRestart = nil
        guard let net, net.tailnet != nil else {
            try? FileManager.default.removeItem(at: paths.netState)
            return
        }
        besideWatch?.stop()
        besideWatch = nil
        let told = connections.filter { $0.route == .tailnet && $0.peer != nil }
        for connection in told { connection.end(.quit) }
        net.leave()
        stopKoreTailnet()
        if let standby = takeOwnStandby() { DispatchQueue.global(qos: .utility).async { standby() } }
        HostJournal.note("korenet off")
    }

    package func setNet(_ on: Bool) throws {
        var next = config
        next.net = on
        try next.save(paths.config)
        config.net = on
        on ? startNet() : stopNet()
    }

    package func reloadNet() {
        config.net = HostConfig.load(paths.config).net
        if config.netOn, let kore = koreTailnet, !kore.alive() { stopNet() }
        config.netOn ? startNet() : stopNet()
        Self.reloaded?()
    }

    nonisolated(unsafe) package static var startHeld: (() -> Void)?
    nonisolated(unsafe) package static var reloaded: (() -> Void)?

    static func phoneCloseHold(_ hc: HostChat) -> String? {
        var hold = closeHold(hc)
        (hold.turn, hold.lastTab) = (false, false)
        return hold.refusal
    }

    func ended(_ connection: LinkClient) {
        movesEnded(connection)
        updateEnded(connection)
        if connections.contains(where: { $0 === connection }), connection.proven { HostJournal.note("disconnect", connection.said) }
        connections.removeAll { $0 === connection }
        if !connection.shownTabs.isEmpty { broadcastWindows() }
        toolCallsEnded(connection)
        HostMemory.releaseSoon()
    }

    func took(_ connection: LinkClient) {
        guard let id = connection.deviceId else { return }
        for old in connections where old !== connection && old.proven && old.deviceId == id {
            old.retired = true
        }
        HostJournal.note("link", ["device": id.uuidString.lowercased(), "took": connection.route.rawValue])
    }

    func replace(_ connection: LinkClient) {
        for old in connections where old !== connection && old.proven {
            if let id = connection.deviceId {
                guard old.deviceId == id, NetPaths.replaces(incoming: connection.route, existing: old.route) else { continue }
                old.end(.replaced)
            } else if old.deviceId == nil, let name = connection.grant?.name, old.grant?.name == name {
                old.end(.replaced)
            }
        }
    }

    func welcome(control: GrantControl) -> LinkMessage.Welcome {
        readGitHub()
        findCLIs()
        return LinkMessage.Welcome(
            proto: LinkVersion(major: LinkProto.major, minor: LinkProto.boxMinor), epoch: epoch,
            host: .init(
                name: ownerName ?? ProcessInfo.processInfo.hostName, koreVersion: Self.version, kind: "box", ghSignedIn: ghSignedIn,
                unsignedBy: UpdateState.load(paths).unsignedBy(current: Self.version), named: ownerName), providers: HostMeta.providers(calls: control == .full, installed: installed),
            policy: .init(sendMaxLevel: .danger, control: control == .full ? .full : .standard),
            caps: ["tx", "attn", "commands", "control", "box", BoxTools.deviceCap, HostSwitch.cap, LinkMessage.Client.boxRuns, BoxTools.budgetsCap, LinkMessage.Client.deviceIds, WindowShown.cap, Reallow.cap] + (offersDeflate ? [LinkZip.cap] : []) + (offersStandby ? [LinkStandby.cap] : []) + [LinkPace.cap, LayoutExport.cap, LayoutExport.authorityCap] + (control != .watch ? ["history", "blob", "diff", SyncTreeWire.cap, DraftFile.cap] : [])
                + (control == .full ? ["stream", "live", "pty", PtyWire.listCap, "git", "move", WindowSide.cap, "copy", "chatCopy", LinkFsOps.cap, LinkFiles.bytesCap, DevicesWire.mergeCap, DevicesWire.vouchCap, RekeyWire.cap, UpdateWire.cap, UpdateWire.pushCap, JobWire.cap, LinkLogins.cap, LinkPolicy.alwaysAllowCap, LinkPolicy.fullAccessCap, LinkPolicy.copyForCap] + (pipes.available ? [LinkPipe.cap] : []) : []))
    }

    func isClosed(_ folder: String) -> Bool { config.closed?.contains(folder) == true }

    @discardableResult
    func setClosed(_ folder: String, _ on: Bool, broadcast: Bool = true) -> Bool {
        guard config.folders.contains(folder), isClosed(folder) != on else { return true }
        var closed = (config.closed ?? []).filter { $0 != folder }
        if on { closed.append(folder) }
        config.closed = closed.isEmpty ? nil : closed
        var saved = true
        do { try config.save(paths.config) } catch {
            saved = false
            HostJournal.note("closed window not saved", ["path": folder, "reason": "\(error)"])
        }
        if broadcast { broadcastWindows() }
        return saved
    }

    var windows: [LinkWindow] {
        let home = HostPaths.home(sessionEnv).path
        return config.folders.filter { folder in !isClosed(folder) || chats.contains { $0.record.folder == folder } }.map { folder in
            let id = Self.windowID(folder)
            let here = chats.filter { $0.record.folder == folder }
            var tabs = here.map { LinkTab(id: LayoutWindow.chatTab($0.id), kind: .chat, title: $0.title, chatId: $0.id) }
            var groups: [LinkGroup]?
            if layoutActive, let kept = layoutStore.layout.windows.first(where: { $0.id == id }) { (tabs, groups) = Self.arranged(kept, here) }
            let mac = shower(of: id)
            let shown = mac?.shownTabs[id].flatMap { chatId in tabs.first { $0.chatId == chatId } }
            return LinkWindow(
                id: id, name: URL(fileURLWithPath: folder).lastPathComponent, path: LinkProjection.homeRelative(folder, home: home),
                tabs: tabs, activeTabId: (shown ?? tabs.last)?.id, groups: groups, trust: services.folderTrust?.state(URL(fileURLWithPath: folder))?.rawValue,
                shownOn: shown != nil ? mac?.shownName : nil)
        }
    }

    private var shownCount = 0

    func nextShown() -> Int {
        shownCount += 1
        return shownCount
    }

    func shownChanged() { broadcastWindows() }

    func shower(of windowId: String) -> LinkClient? {
        connections.filter { $0.proven && $0.routes && $0.shownTabs[windowId] != nil }.max { $0.shownAt < $1.shownAt }
    }

    private func select(_ hc: HostChat, id: String) -> LinkMessage.Result {
        let windowId = Self.windowID(hc.record.folder)
        guard let mac = shower(of: windowId) else { return .init(id: id, ok: false, code: .busy, message: WindowShown.noMac) }
        mac.select(windowId: windowId, chatId: hc.id)
        HostJournal.note("tab shown", ["chat": hc.id, "on": mac.shownName])
        return .init(id: id, ok: true)
    }

    private func broadcastWindows() { broadcast(windows: true, chats: []) }

    func broadcast(windows: Bool = false, chats changed: [HostChat]) {
        noteAttention(changed)
        noteChats()
        if windows || !changed.isEmpty { revs.note(chats: changed.map(\.id), windows: windows) }
        if windows { layoutStore.noteWindows(layoutWindows, alive: Set(self.chats.map(\.id))) }
        guard !connections.isEmpty else { return }
        let windows = windows ? self.windows : nil
        guard !changed.isEmpty || windows != nil else { return }
        var lower: [ChatMeta] = []
        var any: [ChatMeta] = []
        for hc in changed {
            let made = (lower: HostMeta.meta(hc), any: HostMeta.meta(hc, raise: true))
            if let sent = sentMeta[hc.id], sent.lower == made.lower, sent.any == made.any { continue }
            sentMeta[hc.id] = made
            lower.append(made.lower)
            any.append(made.any)
        }
        guard !lower.isEmpty || windows != nil else { return }
        for connection in connections where connection.proven {
            connection.delta(windows: windows, chats: connection.control == .full ? any : lower)
        }
    }

    func noteAttention(_ changed: [HostChat]) {
        var out: [LinkMessage] = []
        for hc in changed { out += attention.changed(hc, present: chats.contains { $0 === hc }) }
        sendAttention(out)
    }

    func attentionSeen(_ args: ControlArgs, id: String) -> LinkMessage.Result {
        guard let chatId = args.chatId, let seen = args.seen else { return .init(id: id, ok: false, code: .invalid, message: "Name the chat and what was seen.") }
        if let event = attention.seen(chat: chatId, upTo: seen) { sendAttention([event]) }
        return .init(id: id, ok: true)
    }

    private func sendAttention(_ messages: [LinkMessage]) {
        guard !messages.isEmpty else { return }
        for connection in connections where connection.proven {
            for message in messages { connection.send(message) }
        }
    }

    private func transcriptChanged(_ hc: HostChat, upserts: [LinkEntry], removed: [String], order: [String]?, turns: [LinkTurn], reset: Bool) {
        for connection in connections where connection.proven && connection.follows(hc.id) {
            if reset {
                connection.txReset(hc)
            } else {
                connection.txDelta(hc, upserts: upserts, removed: removed, order: order, turns: turns)
            }
        }
    }

    package func apply(
        _ command: LinkCommand, id: String, control: GrantControl, phone: Bool = false, fingerprint: Bool = false,
        reply: @escaping @MainActor (LinkMessage.Result) -> Void
    ) -> LinkMessage.Result? {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        guard control != .watch else { return fail(.deniedControl, LinkPolicy.watchOnly) }
        let fullAccess = control == .full && (!phone || fingerprint)
        let hc = command.chatId.flatMap(chat)
        if let ref = command.chatId, hc == nil {
            let missing = missing(ref)
            return fail(missing.code, missing.message)
        }
        if let hc, let refusal = Self.held(hc) { return fail(refusal.code, refusal.message) }
        switch command {
        case .send(_, let text, let blobs):
            guard let hc else { return fail(.goneChat, "") }
            if case .deny(let code, let message) = Self.check(command, HostMeta.facts(hc, raise: control == .full), control: control, fullAccess: fullAccess) { return fail(code, message) }
            if blobs.isEmpty, let name = SlashCommand.renameArgument(text), !name.isEmpty {
                hc.rename(name)
                broadcast(chats: [hc])
                return .init(id: id, ok: true)
            }
            let files = blobs.compactMap { self.blobs[$0] ?? draftUpload($0, hc) }
            guard files.count == blobs.count else { return fail(.goneBlob, "A file wasn't uploaded, or expired. Attach it again.") }
            guard let chat = live(hc) else { return fail(.busy, "Too many CLIs are running on this box.") }
            let taken = hc.id + "/" + id
            guard !sendsTaken.has(taken) else { return .init(id: id, ok: true) }
            guard chat.sendFromLink(text, files: files) else { return fail(.busy, "The chat can't take a message right now.") }
            sendsTaken.add(taken)
            armIdle(hc)
            broadcast(chats: [hc])
            return .init(id: id, ok: true)
        case .stop:
            hc?.chat?.stop()
            return .init(id: id, ok: true)
        case .answer(_, let cardId, let action, _, let answers):
            defer { if hc?.chat?.approvals.pending.contains(where: { $0.id == cardId }) == false { hc?.stream.add(.approvalWithdrawn(cardId), by: nil) } }
            guard let hc else { return fail(.goneChat, "") }
            if case .deny(let code, let message) = Self.check(command, HostMeta.facts(hc, raise: control == .full), control: control, fullAccess: fullAccess) { return fail(code, message) }
            guard let chat = hc.chat else { return fail(.goneCard, "That was answered or withdrawn.") }
            if cardId == chat.approvals.planReadyCard { return planReady(chat, action == .implement ? .implement : .stay, id: id) }
            guard let approval = chat.approvals.pending.first(where: { $0.id == cardId }) else { return fail(.goneCard, "That was answered or withdrawn.") }
            let decision: Decision
            switch action {
            case .allow: decision = .allow
            case .deny: decision = .deny
            case .approvePlan: decision = .approvePlan(autoAcceptEdits: false)
            case .approvePlanAcceptEdits where control == .full: decision = .approvePlan(autoAcceptEdits: true)
            case .keepPlanning: decision = .keepPlanning
            case .submitAnswers: decision = .answers(answers ?? [:])
            default: return fail(.action, "That card doesn't take that answer.")
            }
            chat.answer(approval, decision)
            broadcast(chats: [hc])
            return .init(id: id, ok: true)
        case .setMode(_, let modeId):
            guard let hc else { return fail(.goneChat, "") }
            if case .deny(let code, let message) = Self.check(command, HostMeta.facts(hc, raise: control == .full), control: control, fullAccess: fullAccess) { return fail(code, message) }
            if let line = Self.rootRefusal(hc.provider.id, modeId) { return fail(.raiseMode, line) }
            if let chat = hc.chat {
                chat.setMode(modeId, remember: false)
                hc.noted(chat)
            } else {
                hc.setMode(modeId)
            }
            armIdle(hc)
            broadcast(chats: [hc])
            return .init(id: id, ok: true)
        case .setPlan(_, let on):
            guard let hc else { return fail(.goneChat, "") }
            if case .deny(let code, let message) = Self.check(command, HostMeta.facts(hc, raise: control == .full), control: control, fullAccess: fullAccess) { return fail(code, message) }
            hc.chat?.setPlanMode(on)
            hc.setPlanMode(on)
            armIdle(hc)
            broadcast(chats: [hc])
            return .init(id: id, ok: true)
        case .planReady(_, let choice):
            guard let hc, let chat = hc.chat else { return fail(.goneCard, "No plan is waiting.") }
            if case .deny(let code, let message) = Self.check(command, HostMeta.facts(hc, raise: control == .full), control: control, fullAccess: fullAccess) { return fail(code, message) }
            return planReady(chat, choice, id: id)
        case .new(let windowId, let provider):
            return newChat(id: id, folder: folder(windowId: windowId), provider: provider, modelId: nil)
        case .control(let kind, let args):
            let provider = Registry.provider(args.provider ?? "") ?? hc?.provider
            let levels = Dictionary((provider?.modes ?? []).map { ($0.id, HostMeta.level($0)) }, uniquingKeysWith: { a, _ in a })
            let facts = hc.map { HostMeta.facts($0, raise: control == .full) }
            if case .deny(let code, let message) = LinkPolicy.checkBox(
                kind, args, facts, control: control == .full ? .full : .standard, levels: levels, fullAccess: fullAccess)
            {
                return fail(code, message)
            }
            if kind == .chatNew, let line = Self.rootRefusal(args.provider, args.mode) ?? Self.rootRefusal(args.provider, args.settings?.mode) {
                return fail(.raiseMode, line)
            }
            let held = kind == .chatNew ? LinkPolicy.forkHeld(args, control: control == .full ? .full : .standard, fullAccess: fullAccess) : args
            return self.control(kind, held, id: id, control: control, phone: phone, reply: reply)
        case .unknown:
            return fail(.invalid, LinkPolicy.unknownCommand)
        }
    }

    private func newChat(id: String, folder: String?, provider: String, modelId: String?, args: ControlArgs? = nil) -> LinkMessage.Result {
        guard let folder, config.folders.contains(folder), !HostConfig.missing(folder) else {
            return .init(id: id, ok: false, code: .goneFolder, message: "That folder isn't on this box.")
        }
        if let refusal = sides?.refusal(Self.standard(folder)) { return .init(id: id, ok: false, code: refusal.code, message: refusal.message) }
        if let modelId, !offers(model: modelId, provider) { return .init(id: id, ok: false, code: .invalid, message: "The CLI doesn't offer that model.") }
        if let level = args?.level, !offers(effort: level, provider) { return .init(id: id, ok: false, code: .invalid, message: "The CLI doesn't offer that effort.") }
        let fork = args?.sessionId.flatMap { from in args?.entryId.map { (from: from, at: $0) } }
        guard
            let hc = newChat(
                folder: folder, provider: provider, modelId: modelId, fork: fork, title: args?.title, mode: args?.mode, effort: args?.level,
                settings: args?.settings?.asCopy)
        else {
            return .init(id: id, ok: false, code: .invalid, message: "No such CLI, or the folder isn't served.")
        }
        place(hc, args?.place)
        return .init(id: id, ok: true, chatId: hc.id, windowId: Self.windowID(folder))
    }

    private func planReady(_ chat: Chat, _ choice: LinkCommand.PlanChoice, id: String) -> LinkMessage.Result {
        guard chat.approvals.offerImplementPlan else { return .init(id: id, ok: false, code: .goneCard, message: "No plan is waiting.") }
        switch choice {
        case .implement:
            chat.setPlanMode(false)
            chat.approvals.offerImplementPlan = false
            let ok = chat.sendFromLink("Implement the plan.")
            return .init(id: id, ok: ok, code: ok ? nil : .busy)
        case .stay, .unknown:
            chat.stayInPlanMode()
            return .init(id: id, ok: true)
        }
    }

    private func control(
        _ kind: ControlKind, _ args: ControlArgs, id: String, control: GrantControl, phone: Bool, reply: @escaping @MainActor (LinkMessage.Result) -> Void
    ) -> LinkMessage.Result? {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        switch kind {
        case .chatNew:
            let folder = args.folder.flatMap { HostConfig.normalised($0) } ?? args.windowId.flatMap(self.folder(windowId:))
            return newChat(id: id, folder: folder, provider: args.provider ?? "", modelId: args.modelId, args: args)
        case .chatClose:
            guard let hc = args.chatId.flatMap(chat) else { return fail(.goneChat, "No such chat on this box.") }
            if args.force != true, hc.running { return fail(.confirmClose, "It's working; closing stops it. Send again with force to close.") }
            if phone, let held = Self.phoneCloseHold(hc) { return fail(.confirmClose, "\u{201C}\(Self.title(hc.title))\u{201D}: " + held) }
            close(hc)
            return .init(id: id, ok: true)
        case .windowClose:
            guard let folder = args.windowId.flatMap(self.folder(windowId:)) else { return fail(.goneWindow, "That window isn't on this box any more.") }
            let closing = chats.filter { $0.record.folder == folder }
            if args.force != true, closing.contains(where: \.running) {
                return fail(.confirmClose, "A chat in it is working; closing stops it. Send again with force.")
            }
            if phone {
                for hc in closing {
                    if let held = Self.phoneCloseHold(hc) { return fail(.confirmClose, "\u{201C}\(Self.title(hc.title))\u{201D} in it: " + held) }
                }
            }
            for hc in closing { close(hc, prune: false) }
            let saved = setClosed(folder, true)
            pruneClosed()
            return saved ? .init(id: id, ok: true) : fail(.busy, "Its chats closed, but the box couldn't save the window as closed.")
        case .windowOpen:
            guard let folder = args.windowId.flatMap(self.folder(windowId:)) else { return fail(.goneWindow, "That folder isn't on this box any more.") }
            setClosed(folder, false)
            return .init(id: id, ok: true, windowId: Self.windowID(folder))
        case .tabReopen:
            guard let ref = args.sourceId, closedChats.contains(where: { $0.id == ref }) || chat(ref) != nil else { return fail(.goneChat, "That chat isn't kept any more.") }
            let cap = !phone && control != .full ? LinkPolicy.raiseCap.rawValue : nil
            switch commitOpen(ref, provider: nil, folder: nil, title: nil, ceiling: cap, unarchives: true, terms: { _ in .success(nil) }) {
            case .failure(let refused): return fail(refused.code, refused.message)
            case .success(let (hc, _)): return .init(id: id, ok: true, chatId: hc.id, windowId: Self.windowID(hc.record.folder))
            }
        case .chatSetModel:
            guard let hc = args.chatId.flatMap(chat), let model = args.modelId, offers(model: model, hc.record.provider) else {
                return fail(.invalid, "The chat's CLI doesn't offer that model.")
            }
            if let chat = hc.chat, let option = chat.controls.models.first(where: { $0.id == model }) {
                chat.setModel(option)
                chat.launchModel = model
                if let level = chat.controls.effort, level != hc.record.effort {
                    chat.launchEffort = level
                    hc.setEffort(level)
                }
            } else {
                hc.chat?.launchModel = model
                if let level = fallbackEffort(model, hc) {
                    hc.chat?.launchEffort = level
                    hc.setEffort(level)
                }
            }
            hc.setModel(model)
            broadcast(chats: [hc])
            return .init(id: id, ok: true)
        case .chatSetEffort:
            guard let hc = args.chatId.flatMap(chat), let level = args.level, offers(effort: level, hc.record.provider) else {
                return fail(.invalid, "The chat's CLI doesn't offer that effort.")
            }
            if let chat = hc.chat {
                guard chat.controls.models.isEmpty || chat.controls.effortScale.contains(level) else {
                    return fail(.invalid, "The chat's CLI doesn't offer that effort.")
                }
                chat.setEffort(level)
                chat.launchEffort = level
            }
            hc.setEffort(level)
            broadcast(chats: [hc])
            return .init(id: id, ok: true)
        case .chatSetFast:
            guard let hc = args.chatId.flatMap(chat), let on = args.on else { return fail(.invalid, "Name the chat and on or off.") }
            if let chat = hc.chat {
                guard chat.controls.fastModeShown, on == false || chat.controls.fastOffered != false else {
                    return fail(.invalid, "Fast mode isn't offered for this chat now.")
                }
                chat.setFastMode(on)
            } else if on, !offersFast(hc) {
                return fail(.invalid, "Fast mode isn't offered for this chat now.")
            }
            hc.setFast(on)
            broadcast(chats: [hc])
            return .init(id: id, ok: true)
        case .chatSetPlanAllow:
            guard let hc = args.chatId.flatMap(chat), let on = args.on else { return fail(.invalid, "Name the chat and on or off.") }
            if let refusal = Self.held(hc) { return fail(refusal.code, refusal.message) }
            hc.setPlanAllow(on)
            broadcast(chats: [hc])
            return .init(id: id, ok: true)
        case .foldersList:
            return .init(id: id, ok: true, folders: folders)
        case .folderAdd:
            if phone, control < .full {
                let home = HostPaths.home(sessionEnv).path
                if case .deny(let code, let message) = LinkPolicy.checkHomeFolders(kind, args, home: home) { return fail(code, message) }
                if case .failure(let refusal) = HostFiles(home: home, served: []).place(args.path ?? "", .homeOrServed) {
                    return fail(refusal.code, refusal.message)
                }
            }
            guard let path = args.path, let added = addFolder(path) else { return fail(.goneFolder, "An absolute path to a folder on the box.") }
            return .init(id: id, ok: true, windowId: Self.windowID(added), folders: folders)
        case .folderTrust:
            guard control == .full else { return fail(.deniedControl, "Only a Mac with full control decides a folder's trust.") }
            guard let path = args.path, let on = args.on else { return fail(.invalid, "Name the folder and on or off.") }
            let state: FolderTrust.State = on ? .trusted : .restricted
            if services.folderTrust?.state(URL(fileURLWithPath: path)) != state {
                services.folderTrust?.set(URL(fileURLWithPath: path), state)
                HostJournal.note("folder trust", ["path": path, "state": state.rawValue])
                broadcast(windows: true, chats: [])
            }
            return .init(id: id, ok: true)
        case .authGh:
            guard control == .full else { return fail(.deniedControl, "GitHub's sign-in needs a grant with full control.") }
            return gitHub(id: id, reply: reply)
        case .accountUsage where args.login == nil:
            guard control >= .act else { return fail(.deniedControl, LinkPolicy.watchOnly) }
            planUsage.refresh(args.provider ?? "")
            return .init(id: id, ok: true)
        case .accountSignIn, .accountSubmit, .accountCancel, .accountSignOut, .accountRefresh, .accountList, .accountUsage, .accountSwitch:
            guard control == .full else { return fail(.deniedControl, "Accounts need a grant with full control.") }
            return account(kind, args, id: id, reply: reply)
        case .chatRename, .chatFork, .chatRollback, .chatCompact, .chatSetAutoCompact, .chatRetry, .chatContinue, .chatSendAtReset,
            .chatCancelContinue, .chatSetDraft, .chatSetArsenal, .arsenalStopAll:
            return chatOp(kind, args, id: id, control: control, phone: phone, reply: reply)
        case .arsenalSwitch:
            return switchSaid(args, id: id, control: control, by: phone ? "phone" : "client")
        case .chatSelect:
            guard let hc = args.chatId.flatMap(chat) else { return fail(.goneChat, "No such chat on this box.") }
            return select(hc, id: id)
        case .historyOpen, .historyRename, .historyArchive:
            return historyOp(kind, args, id: id, phone: phone, full: control == .full, reply: reply)
        case .tabMove: return layoutIntent(.tabMove, args, id: id)
        case .groupSet: return layoutIntent(.groupSet, args, id: id)
        case .groupEdit: return layoutIntent(.groupEdit, args, id: id)
        case .groupUngroup: return layoutIntent(.groupUngroup, args, id: id)
        case .groupClose: return layoutIntent(.groupClose, args, id: id, phone: phone)
        case .boardNew: return layoutIntent(.boardNew, args, id: id)
        case .boardAttach: return layoutIntent(.board(.attach), args, id: id)
        case .boardDetach: return layoutIntent(.board(.detach), args, id: id)
        case .boardSection: return layoutIntent(.board(.section), args, id: id)
        case .boardClose: return layoutIntent(.board(.close), args, id: id)
        case .windowReopen: return layoutIntent(.windowReopen, args, id: id)
        case .chatReminder:
            return chatReminder(args, id: id)
        case .attnAck:
            return attentionSeen(args, id: id)
        case .windowShown, .macStayAwake, .accountRemove, .accountPrivacy, .syncWatch, .syncUnwatch, .syncTree, .layoutImport, .layoutRollback, .fsList, .fsRead,
            .fsMkdir, .fsWrite,
            .fsCreate, .fsRename, .fsDelete, .fsSearch, .fsWatch, .fsCopy, .fsCount, .fsCancel, .chatRelease, .chatAdopt, .chatMirror, .syncFlush,
            .chatCopy, .chatAdoptCopy, .windowSide, .chatCopyVia, .syncApply, .fsStat, .fsFind, .fsUsage, .fsWork, .accountImport, .accountExport,
            .accountFingerprints, .pipeOpen, .pipeExpect, .pipeSend:
            return fail(.invalid, LinkPolicy.notTaken)
        }
    }

    func findCLIs() {
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) {
                var found: [String: Bool] = [:]
                for provider in Registry.all { found[provider.id] = await CLIExecutable.located(provider.id) != nil }
                return found
            }.value
            self?.installed = found
            self?.planUsage.update()
        }
    }

    private func readGitHub() {
        guard ghRead.map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        ghRead = Date()
        let environment = sessionEnv
        Task { [weak self] in
            let now = await Task.detached(priority: .utility) { await GitHubLogin.signedIn(environment: environment) }.value
            guard let self, now != self.ghSignedIn else { return }
            self.ghSignedIn = now
            let rev = self.revs.note(extras: true)
            for connection in self.connections where connection.proven {
                connection.send(.delta(rev: connection.sent(rev), windows: nil, chats: nil, removed: nil, extras: LinkExtras(ghSignedIn: now)))
            }
        }
    }

    private func gitHub(id: String, reply: @escaping @MainActor (LinkMessage.Result) -> Void) -> LinkMessage.Result? {
        if ghLogin?.isRunning == true { ghLogin?.terminate() }
        let environment = sessionEnv
        ghLogin = GitHubLogin.start(
            environment: environment,
            started: { found, said in
                Task { @MainActor in
                    if let found {
                        reply(.init(id: id, ok: true, url: found.url, authCode: found.code))
                    } else {
                        let line = said.split(separator: "\n").last.map(String.init) ?? "gh didn't give a code."
                        reply(.init(id: id, ok: false, code: .invalid, message: line))
                    }
                }
            },
            ended: { [weak self] ok in
                Task { @MainActor in
                    guard let self else { return }
                    self.ghLogin = nil
                    self.ghSignedIn = await Task.detached(priority: .utility) { await GitHubLogin.signedIn(environment: environment) }.value
                    reply(.init(id: id + ":done", ok: ok, message: ok ? "gh is signed in." : "gh didn't sign in."))
                    let rev = self.revs.note(extras: true)
                    for connection in self.connections where connection.proven {
                        connection.send(.delta(rev: connection.sent(rev), windows: nil, chats: nil, removed: nil, extras: LinkExtras(ghSignedIn: self.ghSignedIn)))
                    }
                }
            })
        return nil
    }

    static func check(_ command: LinkCommand, _ facts: LinkPolicy.ChatFacts, control: GrantControl, fullAccess: Bool = false) -> LinkPolicy.Verdict {
        LinkPolicy.check(command, facts, control: control == .full ? .full : .standard, fullAccess: fullAccess)
    }

    static func signInFolder(cli: String, login: String?, accounts: HostAccounts) throws -> URL? {
        guard cli == "claude", let login else { return nil }
        return try accounts.signInFolder(login)
    }

    private func account(_ kind: ControlKind, _ args: ControlArgs, id: String, reply: @escaping @MainActor (LinkMessage.Result) -> Void) -> LinkMessage.Result? {
        guard let provider = args.provider.flatMap(Registry.provider) else { return .init(id: id, ok: false, code: .invalid, message: "No such CLI.") }
        let answer = reply
        let reply: @MainActor (LinkMessage.Result) -> Void = { result in
            answer(result)
            HostMemory.releaseSoon()
        }
        let ops = provider.account
        let cli = provider.id
        guard case .account(let op) = kind.route else { return .init(id: id, ok: false, code: .invalid, message: LinkPolicy.notTaken) }
        switch op {
        case .accountRefresh:
            if cli == "codex", HostLoginMoves.isPaused(HostLoginMoves.codexKey, state: paths.state) {
                return .init(id: id, ok: false, code: .invalid, message: HostAccounts.Failure.codexMoving.localizedDescription)
            }
            let login = cli == "claude" ? args.login ?? args.chatId.flatMap(chat).map { $0.record.account ?? LinkAccount.main } : nil
            let accounts = accounts
            Task {
                let read = await Self.readAccount { if let login { try await accounts.status(login) } else { try await ops.calls.status() } }
                reply(Self.told(id: id, provider: cli, reading: read.lapsed ? .signedOut : read.reply.map(ops.parse), why: read.why))
            }
            return nil
        case .accountUsage where cli == "codex":
            guard args.login == LinkAccount.main else { return .init(id: id, ok: false, code: .goneLogin, message: "Codex keeps one login on a box.") }
            let usage = planUsage
            Task {
                do {
                    let reading = try await usage.read(cli, LinkAccount.main)
                    usage.take(cli, login: LinkAccount.main, reading: reading)
                    reply(.init(id: id, ok: true, reading: reading))
                } catch {
                    reply(.init(id: id, ok: false, code: .invalid, message: AccountReason.of(error) ?? "Couldn't read Codex's usage."))
                }
            }
            return nil
        case .accountList, .accountUsage, .accountSwitch:
            return claudeAccounts(kind, args, id: id, reply: reply)
        case .accountSignIn:
            let method = ops.methods.first { $0.id == (args.method ?? Self.boxMethod[cli]) } ?? ops.methods.first
            guard let method else { return .init(id: id, ok: false, code: .invalid, message: "No sign-in method.") }
            let home = URL(fileURLWithPath: NSHomeDirectory())
            let folder: URL?
            do { folder = try Self.signInFolder(cli: cli, login: args.login, accounts: accounts) } catch {
                return .init(id: id, ok: false, code: .invalid, message: error.localizedDescription)
            }
            Task { [weak self] in
                var paged = false
                do {
                    let handle = try await HostAccounts.pinned(folder) {
                        try await ops.calls.signIn(method.mechanism, SignInContext(folder: home, open: { _ in }))
                    }
                    self?.signIns[cli] = handle
                    let page = [handle.url?.absoluteString, handle.manualURL?.absoluteString, handle.code.map { "code " + $0 }].compactMap { $0 }
                    reply(.init(id: id, ok: true, message: page.joined(separator: " ")))
                    paged = true
                    _ = try await handle.wait()
                    self?.signIns[cli] = nil
                    let read = await Self.readAccount { try await HostAccounts.pinned(folder) { try await ops.calls.status() } }
                    reply(Self.told(id: id + ":done", provider: cli, reading: read.lapsed ? .signedOut : read.reply.map(ops.parse), why: read.why))
                } catch {
                    self?.signIns[cli] = nil
                    reply(.init(id: paged ? id + ":done" : id, ok: false, code: .invalid, message: AccountReason.of(error) ?? "Couldn't sign in."))
                }
            }
            return nil
        case .accountSubmit:
            guard let handle = signIns[cli], let submit = handle.submit else { return .init(id: id, ok: false, code: .invalid, message: "No sign-in waits for a code.") }
            let input = args.input ?? ""
            Task {
                let done = (try? await submit(input)) != nil
                reply(.init(id: id, ok: done, code: done ? nil : .invalid))
            }
            return nil
        case .accountCancel:
            if let handle = signIns.removeValue(forKey: cli) { Task { await handle.cancel() } }
            return .init(id: id, ok: true)
        case .accountSignOut:
            // Never run a CLI sign-out: it revokes the login's tokens on every machine.
            return .init(id: id, ok: false, code: .invalid, message: LinkPolicy.boxSignOutRefused)
        case .accountRemove, .accountPrivacy:
            return .init(id: id, ok: false, code: .invalid, message: LinkPolicy.notTaken)
        }
    }

    private func claudeAccounts(
        _ kind: ControlKind, _ args: ControlArgs, id: String, reply: @escaping @MainActor (LinkMessage.Result) -> Void
    ) -> LinkMessage.Result? {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        guard args.provider == "claude" else { return fail(.invalid, LinkPolicy.boxAccountsClaudeOnly) }
        let accounts = accounts
        let hc = args.chatId.flatMap(chat)
        if args.chatId != nil, hc == nil { return fail(.goneChat, "That chat isn't on the box any more.") }
        if let hc, hc.record.provider != "claude" { return fail(.invalid, LinkPolicy.boxAccountsClaudeOnly) }
        let folder = hc?.record.folder ?? args.folder.map(Self.standard)
        guard case .account(let op) = kind.route else { return fail(.invalid, LinkPolicy.notTaken) }
        switch op {
        case .accountList:
            let usage = planUsage
            Task {
                let list = await accounts.list()
                usage.listed(list)
                reply(
                    .init(
                        id: id, ok: true, accounts: list, login: hc.map { $0.record.account ?? LinkAccount.main },
                        folderLogin: folder.map { accounts.folderDefault($0) ?? LinkAccount.main }))
            }
            return nil
        case .accountUsage:
            guard let login = args.login, accounts.exists(login) else { return fail(.goneLogin, "That account isn't on the box any more.") }
            let usage = planUsage
            Task {
                do {
                    let reading = try await accounts.usage(login)
                    usage.take("claude", login: login, reading: reading)
                    reply(.init(id: id, ok: true, reading: reading))
                } catch {
                    reply(.init(id: id, ok: false, code: .invalid, message: AccountReason.of(error) ?? "Couldn't read that account's usage."))
                }
            }
            return nil
        case .accountSwitch:
            guard let login = args.login, accounts.exists(login) else { return fail(.goneLogin, "That account isn't on the box any more.") }
            guard let folder, config.folders.contains(folder) else { return fail(.goneFolder, "That folder isn't on this box.") }
            accounts.setFolderDefault(folder, login)
            if let hc { switchAccount(hc, to: login) }
            return .init(id: id, ok: true, login: hc.map { $0.record.account ?? LinkAccount.main }, folderLogin: accounts.folderDefault(folder) ?? LinkAccount.main)
        case .accountSignIn, .accountSubmit, .accountCancel, .accountRemove, .accountSignOut, .accountRefresh, .accountPrivacy:
            return fail(.invalid, LinkPolicy.notTaken)
        }
    }

    func switchAccount(_ hc: HostChat, to login: String) {
        let account: String? = login == LinkAccount.main ? nil : login
        guard hc.record.account != account else { return }
        hc.setAccount(account)
        HostJournal.note("account switch", ["chat": hc.id, "account": login])
        defer { broadcast(chats: [hc]) }
        guard let chat = hc.chat else { return }
        if chat.hasWork { chat.stopAllWork() }
        chat.accountChanged()
    }

    func fallbackEffort(_ model: String, _ hc: HostChat) -> String? {
        guard let cli = clis.first(where: { $0.provider == hc.record.provider }),
            let option = cli.models.first(where: { $0.id == model }), let current = hc.record.controls?.effort ?? hc.record.effort
        else { return nil }
        let level = EffortScale.fallback(current, offered: option.efforts, scale: cli.effortScale)
        return level == current ? nil : level
    }

    func offersFast(_ hc: HostChat) -> Bool {
        guard let model = hc.record.controls?.modelId ?? hc.record.modelId,
            let option = clis.first(where: { $0.provider == hc.record.provider })?.models.first(where: { $0.id == model })
        else { return true }
        return option.fast
    }

    static let boxMethod = ["claude": "claudeai", "codex": "chatgptDeviceCode"]

    static func readAccount(
        _ status: () async throws -> KoreCore.JSONValue
    ) async -> (reply: KoreCore.JSONValue?, why: String?, lapsed: Bool) {
        do { return (try await status(), nil, false) } catch { return (nil, AccountReason.of(error), LoginLapse.of(error)) }
    }

    package static func told(id: String, provider: String, reading: AccountReading?, why: String? = nil) -> LinkMessage.Result {
        let message: String =
            switch reading {
            case .signedIn(let identity)?: "Signed in" + (identity.email.map { " as " + $0 } ?? "") + "."
            case .signedOut?: "\(provider) isn't signed in."
            case nil: "Couldn't read \(provider)'s account" + (why.map { ": " + $0 } ?? ".")
            }
        var result = LinkMessage.Result(id: id, ok: reading != nil, message: message)
        switch reading {
        case .signedIn(let identity)?:
            result.signedIn = true
            result.account = LinkIdentity(identity)
        case .signedOut?: result.signedIn = false
        case nil: break
        }
        return result
    }
}
