import Foundation
import KoreCore
import Observation

@MainActor @Observable
package final class Chat: Identifiable {
    package let id = UUID()
    package let provider: ProviderDescriptor
    package var folder: URL
    package private(set) var transcriptView: any ChatTranscript
    package let ui: AnyObject
    @ObservationIgnored package let services: any ChatServices
    package let approvals = ApprovalsStore()
    package let controls: ControlsStore
    package let status: ChatStatus
    package let context = ContextStore()
    package let commands = CommandsStore()

    package var attachments: [Attachment] = [] {
        didSet { if attachments.map(\.id) != oldValue.map(\.id) { composerDraftChanged() } }
    }
    package var draft = "" {
        didSet { if draft != oldValue { composerDraftChanged() } }
    }
    package var command: SlashCommand? {
        didSet { if command != oldValue { composerDraftChanged() } }
    }
    @ObservationIgnored package var onDraftChanged: (() -> Void)?
    @ObservationIgnored package var onWorkChanged: (() -> Void)?
    @ObservationIgnored package var restoringComposerDraft = false
    package var slashClosed = false
    @ObservationIgnored package var launchModel: String?
    @ObservationIgnored package var launchEffort: String?
    @ObservationIgnored package var launchFastMode: Bool?
    @ObservationIgnored package var launchEnvironment: (@MainActor () throws -> [String: String])?

    @ObservationIgnored let engine: ChatEngine
    package var backendTap: (@MainActor (ChatEvent) -> Void)? {
        get { engine.rawTap }
        set { engine.rawTap = newValue }
    }
    @ObservationIgnored package var ownTap: (@MainActor (ChatEvent) -> Void)?
    @ObservationIgnored package var returnsToComposer: (@MainActor (_ id: String?, _ text: String) -> Bool)?
    @ObservationIgnored package var automatic = true
    private var backend: (any ChatBackend)? { engine.backend }

    package func agentRulesChanged() {
        let backend = backend
        Task { await backend?.agentRulesChanged() }
    }

    var answeredThere: Bool { backend?.followsUpThere == true }
    package var storyBackend: AnyObject? { backend }
    @ObservationIgnored private let resume: SessionSummary?
    package var resumedUpdated: Date? { resume?.updated }
    package var resumedFile: String? { resume.flatMap { $0.id == status.sessionId ? $0.file?.path : nil } }
    @ObservationIgnored package let fork: ForkPoint?
    @ObservationIgnored private var forkedFrom: String?
    @ObservationIgnored package var copiedFrom: String?
    @ObservationIgnored package let imported: ImportedHistory?
    @ObservationIgnored private var importedEvents: [ChatEvent]?
    @ObservationIgnored private(set) var awaitingHistory: Bool
    @ObservationIgnored private var held: [ChatEvent] = []
    @ObservationIgnored private var waiting: [String: (text: String, files: [Attachment], at: Date)] = [:]
    @ObservationIgnored private var waitingOrder: [String] = []
    @ObservationIgnored private var waitingForNetwork = false
    package var isWaitingForNetwork: Bool { waitingForNetwork }
    @ObservationIgnored private var networkObserver: (any NSObjectProtocol)?
    package private(set) var connection = Connection.ok
    @ObservationIgnored private var heardAt = SuspendingClock.now
    @ObservationIgnored var awakeNow: () -> SuspendingClock.Instant = { SuspendingClock.now }
    @ObservationIgnored private var cliRetrying = false
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var stopFallback: Task<Void, Never>?
    @ObservationIgnored private var turnSerial = 0
    @ObservationIgnored private var turnTally: TurnTally?
    package static let stallAfter = HostSetting<TimeInterval>(90)
    @ObservationIgnored package weak var original: Chat?
    @ObservationIgnored package private(set) var shown = false
    @ObservationIgnored private let compactMemory: AutoCompactMemory
    @ObservationIgnored private var ownAutoCompact = false
    package var ownsAutoCompact: Bool { ownAutoCompact }
    @ObservationIgnored package var settingsChangedAt: Date?
    @ObservationIgnored private var autoCompactDue = false
    @ObservationIgnored private var continueAfterCompaction = false
    @ObservationIgnored private var lastTurnCompleted = false
    @ObservationIgnored private var overflowDue = false
    @ObservationIgnored private var overflowRescued = false
    @ObservationIgnored package var compactAfterTurn = false
    @ObservationIgnored package var alwaysAllowed = false
    @ObservationIgnored package var reportHandoff: ((_ to: UUID, _ from: Chat, _ report: MessageSender) -> Void)?
    @ObservationIgnored package var reportHold: ((_ key: String, _ report: MessageSender) -> Void)?
    @ObservationIgnored package var arsenalReportKey: String?
    @ObservationIgnored package var takesReports: (() -> Bool)?
    @ObservationIgnored package var senderLookup: ((_ key: String) -> Chat?)?
    @ObservationIgnored package var rolledBackHere: ((_ cut: Set<String>) -> Void)?
    func senderChat(_ key: String) -> Chat? { senderLookup.map { $0(key) } ?? Self.arsenalChat?(key) }
    @ObservationIgnored package var arsenalReportTo: UUID? {
        didSet {
            if arsenalReportTo == nil {
                keepReportTo(nil)
                arsenalReportHeld = false
                arsenalCardsReported = []
                arsenalRearmed = false
            }
        }
    }
    @ObservationIgnored var arsenalReported: (to: UUID, at: Date)?
    @ObservationIgnored var arsenalRearmed = false
    @ObservationIgnored var arsenalWakeTurnDue = false
    @ObservationIgnored var arsenalWakeID: String?
    @ObservationIgnored package var arsenalReportHeld = false
    @ObservationIgnored var arsenalOwnerJoined = false
    @ObservationIgnored var arsenalHeldStopped = false
    @ObservationIgnored var arsenalCardsReported: Set<String> = []
    @ObservationIgnored var arsenalRecordKept = ArsenalRecord()
    @ObservationIgnored var arsenalRecordRead: String?
    @ObservationIgnored var arsenalAwaitingTurn: String?
    @ObservationIgnored var arsenalOrigin: String?
    @ObservationIgnored var arsenalWakeDue = false
    var reportsHeld = false
    package var boxReportsHeld = false
    @ObservationIgnored package var opener: ArsenalOpener? {
        didSet {
            guard opener != oldValue else { return }
            onOpenerChanged?()
            if ArsenalHelpers.isHelper(opener) != ArsenalHelpers.isHelper(oldValue), let backend {
                let on = isHelper, before = fileGuardSync
                fileGuardSync = Task { await before?.value; await backend.setFileGuard(on) }
            }
        }
    }
    @ObservationIgnored private var fileGuardSync: Task<Void, Never>?
    @ObservationIgnored package var onOpenerChanged: (() -> Void)?
    @ObservationIgnored var arsenalDeeds: [ArsenalDeed] = []
    @ObservationIgnored package var arsenalArchiveAtEnd = false
    @ObservationIgnored package var arsenalArchived: [String] = []
    var rollbackOrphans: [Chat] = []
    @ObservationIgnored private var compactedInTurn = false
    // Both CLIs report a cancelled compaction as a failure.
    @ObservationIgnored private var stoppingCompaction = false
    @ObservationIgnored private var continueSent = false
    @ObservationIgnored private var retryingStalled = false
    @ObservationIgnored var heldPaused = false
    @ObservationIgnored var heldPausedPastStart = false
    @ObservationIgnored var heldReleaseDue = false

    var arsenalCarriesOn: Bool {
        continueSent || continueAfterCompaction || retryingStalled || continuation.pending != nil
    }
    @ObservationIgnored private var inContinueTurn = false
    @ObservationIgnored private var relaunchDue = false
    @ObservationIgnored private var stoppedForAccount = false
    private var workEpoch: UInt64 { engine.workEpoch }
    package private(set) var accountRestartPending = false
    package private(set) var interruptedByAccount = false
    package private(set) var interruptedForResources = false
    package private(set) var resourcesOn = "the Mac"
    @ObservationIgnored private var guardNote: String?

    private func currentWork(_ epoch: UInt64) -> Bool { engine.currentWork(epoch) }
    @ObservationIgnored private var turnBegan: (id: TurnID, at: Date)?
    @ObservationIgnored private lazy var continuation = makeContinuation()
    package private(set) var continuesAt: Date?
    package private(set) var limitReset: (turn: TurnID, at: Date)?
    package private(set) var sendsAtReset: (command: SlashCommand?, draft: String, attachments: [Attachment], since: Date)?
    @ObservationIgnored private var awakeForReset = false
    package private(set) var closed = false
    var reminderState: ReminderState?
    @ObservationIgnored package var onReminderChanged: (() -> Void)?
    @ObservationIgnored package var reminders = Reminders.shared
    package internal(set) var restoreOffer: FileRestorePlan?
    package internal(set) var restoreOfferNotice: UUID?

    package init(
        provider: ProviderDescriptor, folder: URL, resume session: SessionSummary? = nil, fork: ForkPoint? = nil,
        forkedFrom: String? = nil, imported: ImportedHistory? = nil, modeMemory: ModeMemory,
        compactMemory: AutoCompactMemory, services: any ChatServices
    ) {
        self.provider = provider
        self.services = services
        engine = ChatEngine(provider: provider, services: services)
        transcriptView = services.makeTranscript()
        ui = services.makeViewState()
        self.folder = folder
        resume = session
        self.fork = fork
        self.forkedFrom = forkedFrom
        self.imported = imported ?? session.flatMap { ImportedHistory.of(session: $0.id) }
        awaitingHistory = session != nil
        controls = ControlsStore(provider: provider, memory: modeMemory) { [services] in services.modelsListed($0, $1) }
        self.compactMemory = compactMemory
        if fork == nil, let id = session?.id, let own = compactMemory.point(chat: id) {
            context.autoCompactAt = own
            ownAutoCompact = true
        }
        if fork == nil, let id = session?.id { controls.restorePlanAllow(chat: id) }
        modeCeiling = session.flatMap { ModeCeilings.at($0.id) }
        controls.mode = provider.held(controls.mode, under: modeCeiling)
        status = ChatStatus(resume: fork == nil ? session : nil)
        if fork != nil { status.name = session?.title }
        transcriptView.providerName = provider.name
        transcriptView.chatID = { [weak self] in self?.sessionId }
        arsenalOrigin = fork?.from
        wireSenders(transcriptView)
        transcriptView.provider = provider
        services.register(self)
        if let imported = self.imported {
            engine.beforeHistory = { [weak self] in
                let events = await imported.events()
                return {
                    self?.importedEvents = events
                    self?.engine.beforeHistory = nil
                }
            }
        }
    }

    package let agentPass = AgentPasses.make()
    package var arsenal: ArsenalTier? {
        didSet {
            guard oldValue == nil, arsenal != nil else { return }
            Task { @MainActor [weak self] in self?.arsenalReportsBack() }
        }
    }
    package var arsenalLast = ArsenalTier.watch
    @ObservationIgnored package var arsenalTold: ArsenalTier?
    @ObservationIgnored package var arsenalKept: String?
    @ObservationIgnored package var arsenalWaiting = false
    @ObservationIgnored package var arsenalByAgent = false
    @ObservationIgnored package var arsenalOrigins: [String] = []
    package var arsenalKey: String { hostKey ?? id.uuidString }
    @ObservationIgnored package var hostKey: String?

    package var sessionId: String? { status.sessionId }
    package var listedId: String? { sessionId ?? fork?.id }
    package var resumedId: String? { fork == nil ? resume?.id : nil }
    package var resumed: Bool { status.resumed }
    package var hasConversation: Bool { status.hasConversation }
    package var title: String { status.title(fallback: provider.name) }
    package var providerID: String { provider.id }

    package func adoptName(_ newName: String) { status.name = newName }

    package func rename(_ newName: String) {
        Task { await applyRename(newName) }
    }

    package func applyRename(_ newName: String) async {
        let newName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        status.name = newName
        await start()
        guard let backend, (try? await backend.rename(newName)) != nil else { return }
        status.name = newName
    }

    private func tellName(_ event: ChatEvent) {
        guard case .titleAnnounced(let said) = event, let name = status.name, name != said, let backend,
            backend.tellsAnnouncedName
        else { return }
        Task { try? await backend.rename(name) }
    }

    private func typedRename(_ text: String, files: Bool) -> String? {
        guard !files, provider.renames else { return nil }
        return SlashCommand.renameArgument(text)
    }

    private func renameTyped(_ name: String) {
        let line = ChatEvent.notice(name.isEmpty ? SlashCommand.renameUsage : "Renamed to \(name)")
        if awaitingHistory { hold(line) } else { dispatch(line) }
        if !name.isEmpty { rename(name) }
    }

    // Handle /model, /effort, /fast locally: the CLI's own switch silently, and /fast is broken in headless claude.
    package enum TypedControl: Equatable {
        case model(String), effort(String), fast(String)
    }

    package nonisolated static func typedControl(_ text: String) -> TypedControl? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let name = String(trimmed.dropFirst().prefix { !$0.isWhitespace })
        let rest = trimmed.dropFirst(1 + name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "model": return .model(rest)
        case "effort": return .effort(rest)
        case "fast": return .fast(rest.lowercased())
        default: return nil
        }
    }

    package nonisolated static func model(named name: String, in models: [ModelOption]) -> ModelOption? {
        let same = { (a: String) in a.caseInsensitiveCompare(name) == .orderedSame }
        return models.first { same($0.id) } ?? models.first { same($0.name) } ?? models.first { same($0.resolved) }
    }

    private func controlTyped(_ typed: TypedControl) {
        let line = ChatEvent.notice(typedControlLine(typed))
        if awaitingHistory { hold(line) } else { dispatch(line) }
    }

    private func typedControlLine(_ typed: TypedControl) -> String {
        switch typed {
        case .model(let name):
            let models = controls.models
            guard !models.isEmpty else { return "The models aren't listed yet; try again once the chat has started." }
            let names = models.map(\.id).joined(separator: ", ")
            guard !name.isEmpty else { return "Usage: /model <name>, one of: \(names)" }
            guard let option = Self.model(named: name, in: models) else { return "No model \(name) here; one of: \(names)" }
            setModel(option)
            return "Model set to \(option.name)"
        case .effort(let level):
            let offered = controls.currentModel?.efforts ?? []
            guard !offered.isEmpty else { return "This model takes no effort level." }
            let match = offered.first { $0.caseInsensitiveCompare(level) == .orderedSame }
            guard let match else { return "Usage: /effort <level>, one of: \(offered.joined(separator: ", "))" }
            setEffort(match)
            return "Effort set to \(match)"
        case .fast(let arg):
            let on: Bool
            switch arg {
            case "": on = !controls.fastMode
            case "on": on = true
            case "off": on = false
            default: return "Usage: /fast [on|off]"
            }
            guard controls.fastModeEnabled, backend != nil else { return "Fast mode isn't available here now." }
            setFastMode(on)
            return on ? "Fast mode on" : "Fast mode off"
        }
    }

    func dispatch(_ event: ChatEvent, own: Bool = true) {
        let event = stoppedCompaction(sleptOutcome(overflowOutcome(event)))
        let wasRunning = status.isRunning
        defer {
            arsenalRearm(event)
            arsenalReportDone(event, wasRunning: wasRunning)
            arsenalWakeIfDue(event)
            arsenalArchiveDone(event)
            heldAfter(event)
        }
        if own { ownTap?(event) }
        if !own, case .notice(let text, true) = event, GuardLines.isStop(text) {
            interruptedForResources = true
            resourcesOn = GuardLines.box
        }
        if case .historyReplaced(let events) = event {
            replaceHistory(events)
            services.tap(self, event)
            return
        }
        if case .conversationReset(let id) = event {
            resetConversation(to: id)
            return
        }
        let start = services.timeReplay && Self.isReplay(event) ? ContinuousClock.now : nil
        noteHeard(event)
        if case .replayed = event, let line = copiedFrom {
            copiedFrom = nil
            transcriptView.carriedFrom(line, help: line)
        }
        if case .replayed = event { showImported(in: transcriptView) }
        transcriptView.apply(event, preserving: backend?.observedAgents ?? [])
        arsenalRecordSaw(event)
        commands.apply(event)
        noteSinceReplay(event)
        if case .replayed = event, let original = forkedFrom {
            forkedFrom = nil
            transcriptView.forkedFrom(original)
        }
        if case .approvalRequested(let ask) = event, autoAllows(ask) {
            if let stop = railStop(ask) {
                approvals.apply(.approvalRequested(PlanAllowRails.card(ask, stop, cwd: folder.path)))
            } else {
                autoAllow(ask)
            }
        } else if case .approvalRequested(let ask) = event, let ruled = agentRuleAnswer(ask) {
            if ruled.allow {
                autoAllow(ask)
            } else {
                approvals.apply(event)
            }
            note(ruled.line)
        } else {
            approvals.apply(event)
        }
        controls.apply(event)
        if case .replayed = event { controls.mode = provider.held(controls.mode, under: modeCeiling, most: modeMost) }
        arsenalFollowMode()
        noteAgentModeChange(event)
        dropUnofferedMode(event)
        restoreQueued(event)
        if case .sessionIdentified(let id) = event, ownAutoCompact, id != status.sessionId {
            compactMemory.remember(context.autoCompactAt, chat: id)
        }
        if case .sessionIdentified(let id) = event, controls.planAllow, id != status.sessionId, !(backend?.keepsPlanAllow ?? false) {
            controls.keepPlanAllow(chat: id)
        }
        switch event {
        case .sessionIdentified(let id), .conversationReset(let id):
            if let modeCeiling, id != status.sessionId { ModeCeilings.put(modeCeiling, for: id) }
        default: break
        }
        if case .sessionIdentified(let id) = event, let record = imported?.record, record.target.session != id {
            Task.detached { HandoffRecords.alias(record, session: id) }
        }
        noteFork(event)
        tellName(event)
        noteKey(event)
        status.apply(event)
        context.apply(event)
        if case .contextUsage(let usage) = event, provider.id == "codex", !usage.approximate, let window = usage.window,
            let model = controls.modelId ?? launchModel
        {
            HandoffBudget.rememberCodexWindow(window, model: model)
        }
        seedImportedContext(event)
        autoCompactIfDue(event)
        sendHeldAfterCompaction(event)
        afterAccountEvent(event)
        continueAfterLimit(event)
        showBeforeCompaction(event)
        if let start { services.logReplay(ContinuousClock.now - start) }
        if case .replayed = event { showHeld() }
        services.tap(self, event)
        if Self.changesWork(event) { onWorkChanged?() }
        if case .turnFinished = event, stoppingCompaction, context.compacting { dispatch(.compactionStopped) }
        noteModelList(event)
        switch event {
        case .earlierHistory: unloadOld(opening: true)
        case .turnFinished: unloadOld()
        default: break
        }
    }

    static func changesWork(_ event: ChatEvent) -> Bool {
        switch event {
        case .turnStarted, .turnFinished, .exited, .agentSpawned, .agentFinished, .agentResumed, .commandStarted, .commandEnded: true
        default: false
        }
    }

    private func noteKey(_ event: ChatEvent) {
        guard case .sessionIdentified(let id) = event, Self.boxKey(self) == nil else { return }
        ArsenalKeys.moved(listedId ?? self.id.uuidString, to: id)
    }

    private func noteFork(_ event: ChatEvent) {
        guard let key = fork?.id else { return }
        switch event {
        case .sessionIdentified(let id): KoreForks.shared.identified(cli: provider.id, key: key, as: id)
        default: break
        }
    }

    @ObservationIgnored private var sinceReplay: [ChatEvent]?

    private func noteSinceReplay(_ event: ChatEvent) {
        switch event {
        case .replayed: sinceReplay = []
        case .earlierHistory: sinceReplay = nil
        default:
            guard sinceReplay != nil else { return }
            sinceReplay?.append(event)
            if (sinceReplay?.count ?? 0) > 200 { sinceReplay = nil }
        }
    }

    private func replaceHistory(_ events: [ChatEvent]) {
        let store = services.makeTranscript()
        store.providerName = transcriptView.providerName
        store.chatID = transcriptView.chatID
        store.provider = transcriptView.provider
        wireSenders(store)
        showImported(in: store)
        store.apply(.replayed(events))
        arsenalReadIn(store)
        if backend?.historiesWhole != true { for event in sinceReplay ?? [] { store.apply(event) } }
        if let since = transcriptView.pendingSendSince { store.sending(true, at: since) }
        transcriptView = store
        services.transcriptReplaced(self)
        let replay = ChatEvent.replayed(events)
        approvals.apply(replay)
        controls.apply(replay)
        commands.apply(.historyReplaced(events))
        let running = status.isRunning
        status.apply(replay)
        status.setRunning(running)
        context.apply(replay)
        seedImportedContext(replay)
    }

    private func seedImportedContext(_ event: ChatEvent) {
        guard case .replayed = event, context.usage == nil, let imported else { return }
        context.apply(.contextUsage(imported.estimate))
    }

    private func showImported(in store: any ChatTranscript) {
        guard let imported, let events = importedEvents else { return }
        let product = provider.usage.product
        if let cut = imported.cutMark(product: product) { store.carriedFrom(cut.text, help: cut.help) }
        if let summary = imported.summary { store.compactionSummary(summary, title: "Summary of earlier turns") }
        store.apply(.replayed(events))
        store.continued(imported.divider(product: product), help: "Open the \(imported.record.sourceProduct) chat")
    }

    private func showHeld(late: Bool = false) {
        guard awaitingHistory else { return }
        awaitingHistory = false
        let waiting = held
        held = []
        waiting.forEach { dispatch($0) }
        SessionLog.shared.shown(provider.id, chat: sessionId, rows: transcriptView.entries.count, held: waiting.count, late: late)
    }

    static let heldPatience: Duration = .seconds(8)

    private func hold(_ message: ChatEvent) {
        held.append(message)
        guard held.count == 1 else { return }
        Task { [weak self] in
            try? await Task.sleep(for: Self.heldPatience)
            self?.showHeld(late: true)
        }
    }

    private static func isReplay(_ event: ChatEvent) -> Bool { ChatEngine.isReplay(event) }

    private func fail(_ message: String) {
        showHeld()
        dispatch(.notice(message, isError: true))
    }

    package func startOnce() async {
        guard !shown else { return }
        shown = true
        await start()
    }

    package func start() async {
        guard !closed, !Task.isCancelled else { return }
        let epoch = workEpoch
        if let error = await launchCLI() {
            guard currentWork(epoch), !Task.isCancelled, !(error is CancellationError) else { return }
            fail("Couldn't start \(provider.name): \(Self.reason(error))")
            return
        }
        noteActive()
    }

    package static let startRetries = ChatEngine.startRetries

    private func launchCLI() async -> Error? {
        await engine.launch(connect) { [weak self] error in
            guard let self else { return }
            self.dispatch(.notice("Couldn't start \(self.provider.name): \(Self.reason(error)). Trying again…"))
        }
    }

    package func connect() -> any ChatBackend {
        engine.connect({
            var options = BackendOptions(
                folder: folder, resume: resume, mode: controls.mode, planMode: controls.planMode,
                model: launchModel, effort: launchEffort, fork: fork, forkTitle: fork == nil ? nil : status.name)
            options.modeCeiling = modeCeiling
            options.modeMost = modeMost
            options.guardFiles = isHelper
            options.fastMode = launchFastMode
            options.environment = launchEnvironment
            options.guardVariables = GuardOwner.chat(id.uuidString).variables
            options.started = { [weak self] in self?.noteActive() }
            if services.agentTools {
                options.agentPass = agentPass
            } else if let server = services.agentServer(self) {
                options.agentPass = agentPass
                options.agentServer = server
            }
            if let imported {
                options.hiddenRows = Set(imported.record.written)
                options.instructions = imported.record.instructions.map { URL(fileURLWithPath: $0) }
            }
            if options.instructions == nil { options.instructions = services.instructions }
            return options
        }) { [self] event in self.dispatch(event, own: false) }
    }

    package var isWorking: Bool { !closed && (isBusy || !transcriptView.runningAgents.isEmpty) }

    package var hasWork: Bool { !closed && (isWorking || waitingForNetwork || commands.summary.total > 0) }

    package var hasLiveWork: Bool { hasWork || (!closed && queuedCount > 0) }

    package func stopForResources(line: String, modelNote: String, on machine: String = GuardLines.mac) {
        cancelContinue()
        interruptedForResources = true
        resourcesOn = machine
        guardNote = modelNote
        if isBusy || waitingForNetwork { stop() }
        dispatch(.notice("⚠ " + line, isError: true))
    }

    package func noteResources(_ line: String) { dispatch(.notice(line)) }

    package func stopAllWork() {
        cancelContinue()
        if hasWork { interruptedByAccount = true }
        stoppedForAccount = true
        if isBusy || waitingForNetwork { stop() }
        let observed = backend?.observedAgents ?? []
        for agent in transcriptView.runningAgents where !observed.contains(agent) { stopAgent(agent) }
        for command in commands.stoppable where command.owner.sub.map(observed.contains) != true { stopCommand(command.id) }
    }

    package var isBusy: Bool { status.isRunning || context.compacting }

    // Restarting the CLI kills its background commands (dev servers, port-forwards, armed cron jobs).
    private var holdsCLI: Bool { isWorking || commands.summary.total > 0 }

    package static let restAfter = HostSetting<Duration>(.seconds(600))
    @ObservationIgnored private var restTimer: Task<Void, Never>?
    @ObservationIgnored private var lastActive = ContinuousClock.now
    @ObservationIgnored package private(set) var resting = false

    private func noteActive() {
        lastActive = .now
        resting = false
        guard restTimer == nil, !closed, services.restsIdleCLI else { return }
        armRest(after: Self.restAfter.value)
    }

    private func armRest(after wait: Duration) {
        restTimer = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.restTimer = nil
            let due = self.lastActive + Self.restAfter.value
            if due > .now { return self.armRest(after: due - .now) }
            self.restIfIdle()
        }
    }

    private var canRest: Bool {
        !closed && !resting && services.restsIdleCLI && !services.onBox && backend != nil && !hasLiveWork && approvals.pending.isEmpty
            && !relaunchDue && !stoppedForAccount && !accountRestartPending && !awaitingHistory
            && reloadWhenFree == nil && !continueAfterCompaction && !compactAfterTurn && !context.compacting
    }

    private func restIfIdle() {
        guard canRest, let backend else { return }
        let epoch = workEpoch
        engine.chain(after: engine.sending, epoch) { [self] in
            guard canRest, lastActive + Self.restAfter.value <= .now else { return }
            if await backend.rest() {
                resting = true
                services.log("chat-rest", ["cli": provider.id, "chat": status.sessionId])
            }
        }
    }

    private func wake() {
        guard resting, !closed else { return }
        resting = false
        Task { await start() }
    }

    package func accountChanged() {
        cancelContinue()
        guard let backend else { return }
        backend.endRemoteForAccountChange()
        if stoppedForAccount || accountRestartPending {
            stoppedForAccount = false
            relaunchDue = false
            restartCLI(reason: "account changed", clearingWork: true)
            return
        }
        relaunchDue = true
        relaunchIfDue()
    }

    private func relaunchIfDue() {
        guard relaunchDue, !holdsCLI, let backend else { return }
        relaunchDue = false
        let epoch = engine.newWork()
        let previous = engine.sending
        previous?.cancel()
        transcriptView.sending(false)
        for id in waitingOrder.reversed() { dispatch(.queuedMessage(id: id, .dropped)) }
        engine.chain(after: previous, epoch) { [self] in
            await backend.relaunch(reason: "account changed")
            guard currentWork(epoch), !Task.isCancelled else { return }
            try? await backend.start()
        }
    }

    @ObservationIgnored private var reloadWhenFree: (@MainActor () -> Void)?

    package func whenFree(_ reload: @escaping @MainActor () -> Void) {
        if holdsCLI, reloadWhenFree == nil {
            reloadWhenFree = reload
        } else {
            reloadWhenFree = nil
            reload()
        }
    }

    private func afterAccountEvent(_ event: ChatEvent) {
        switch event {
        case .turnFinished(_, .authFailed, _):
            let provider = provider.id
            services.refreshAccount(provider)
            relaunchIfDue()
        case .turnFinished, .agentFinished, .commandEnded:
            noteActive()
            if case .agentFinished = event, relaunchDue || reloadWhenFree != nil { transcriptView.drawNow() }
            relaunchIfDue()
            if !holdsCLI, let reload = reloadWhenFree {
                reloadWhenFree = nil
                reload()
            }
        case .exited:
            relaunchDue = false
        default:
            break
        }
    }

    private func noteHeard(_ event: ChatEvent) {
        switch event {
        case .connection(let state):
            if state != .offline { cliRetrying = if case .retrying = state { true } else { false } }
            guard state != connection else { return }
            connection = state
            let attempt: String? = if case .retrying(let n?, let of?) = state { "\(n)/\(of)" } else { nil }
            SessionLog.shared.connection(provider.id, chat: sessionId, state: Self.name(state), attempt: attempt)
        case .turnStarted:
            turnSerial &+= 1
            heardAt = awakeNow()
            let tally = TurnTally()
            turnTally = tally
            LogTurns.set(tally.id, chat: sessionId)
            startWatchdog()
        case .turnFinished(_, let outcome, let duration):
            endWatch()
            endTurnLine(Self.name(outcome), duration: duration)
        case .exited:
            endWatch()
            endTurnLine("exited", duration: nil)
        default:
            guard !Self.isReplay(event) else { return }
            turnTally?.count(event)
            if case .sessionIdentified(let id) = event, let turnTally { LogTurns.set(turnTally.id, chat: id) }
            (heardAt, cliRetrying) = (awakeNow(), false)
            if connection == .stalled {
                connection = .ok
                transcriptView.connected(.ok)
                SessionLog.shared.connection(provider.id, chat: sessionId, state: "ok")
            }
        }
    }

    private func endTurnLine(_ outcome: String, duration: Duration?) {
        guard let tally = turnTally ?? (duration == nil && outcome == "exited" ? nil : TurnTally()) else { return }
        turnTally = nil
        LogTurns.set(nil, chat: sessionId)
        let ms = duration.map { Int($0.components.seconds * 1000 + $0.components.attoseconds / 1_000_000_000_000_000) }
            ?? Int(Date().timeIntervalSince(tally.started) * 1000)
        SessionLog.shared.turn(tally, provider.id, chat: sessionId, model: controls.modelId ?? launchModel, outcome: outcome, ms: ms)
    }

    private func endWatch() {
        watchdog?.cancel()
        watchdog = nil
        stopFallback?.cancel()
        stopFallback = nil
        (connection, cliRetrying) = (.ok, false)
    }

    private func startWatchdog() {
        guard watchdog == nil else { return }
        heardAt = awakeNow()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(min(10, Self.stallAfter.value / 3)))
                guard let self, !Task.isCancelled else { return }
                guard self.status.isRunning else {
                    self.watchdog = nil
                    return
                }
                self.checkStall()
            }
        }
    }

    func checkStall() {
        let quiet = Double((awakeNow() - heardAt).components.seconds)
        guard services.watchesStall, quiet > Self.stallAfter.value, services.isOnline, !waitingForNetwork, !cliRetrying,
            approvals.pending.isEmpty, !context.compacting, connection != .stalled else { return }
        guard !transcriptView.workRunning else { return }
        connection = .stalled
        transcriptView.connected(.stalled)
        SessionLog.shared.connection(provider.id, chat: sessionId, state: Self.name(.stalled), quiet: Int(quiet))
    }

    package func retryStalled() {
        guard !closed, !accountRestartPending, status.isRunning,
              connection == .stalled,
              approvals.pending.isEmpty, !context.compacting else { return }
        SessionLog.shared.rescue(provider.id, chat: sessionId, action: "retry")
        cancelContinue()
        retryingStalled = true
        defer { retryingStalled = false }
        restartCLI(reason: "stalled")
        deliver("Continue", [])
    }

    package func retryTurn(_ id: String) {
        guard !closed, !accountRestartPending, !isBusy, approvals.pending.isEmpty,
              transcriptView.retryableTurn == id else { return }
        SessionLog.shared.rescue(provider.id, chat: sessionId, action: "retry-ended")
        restartCLI(reason: "retry ended")
        continueTurn()
    }

    package func retryOn(_ id: String, model option: ModelOption) {
        guard !closed, !accountRestartPending, !isBusy, approvals.pending.isEmpty,
              transcriptView.retryableTurn == id, let backend else { return }
        SessionLog.shared.rescue(provider.id, chat: sessionId, action: "retry-on")
        controls.modelId = option.id
        let level = EffortScale.fallback(controls.effort, offered: option.efforts, scale: controls.effortScale)
        if let level, level != controls.effort { setEffort(level) }
        Task {
            do {
                try await backend.setModel(option.id)
            } catch {
                return fail("Couldn't switch model: \(error)")
            }
            guard transcriptView.retryableTurn == id, !isBusy else { return }
            continueTurn()
        }
    }

    package func addContext(_ id: String) {
        let message = transcriptView.prompt(of: id) ?? ""
        draft = [Refusal.context, message, draft].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private func restartCLI(reason: String, clearingWork: Bool = false) {
        guard !closed, let backend else { return }
        let clearingWork = clearingWork || accountRestartPending
        if clearingWork { accountRestartPending = true }
        let epoch = engine.newWork()
        relaunchDue = false
        engine.cancelSending()
        transcriptView.sending(false)
        waitingForNetwork = false
        for id in waitingOrder.reversed() { dispatch(.queuedMessage(id: id, .dropped)) }
        if status.isRunning { dispatch(.turnFinished(nil, .interrupted, duration: nil)) }
        status.setRunning(false)
        engine.chain(after: nil, epoch) { [self] in
            if clearingWork {
                guard await backend.relaunchAfterAccountChange() else { return }
            } else {
                await backend.relaunch(reason: reason)
            }
            guard currentWork(epoch), !Task.isCancelled else { return }
            if clearingWork {
                let observed = backend.observedAgents
                for approval in approvals.pending { dispatch(.approvalWithdrawn(approval.id)) }
                for command in commands.all where command.isLive && command.owner.sub.map(observed.contains) != true {
                    dispatch(.commandEnded(id: command.id, .stopped(by: .user), at: .now))
                }
                transcriptView.drawNow()
                for agent in transcriptView.runningAgents where !observed.contains(agent) {
                    dispatch(.agentFinished(id: agent, .stopped, result: nil))
                }
                context.end()
                dispatch(.exited(status: 0))
                transcriptView.drawNow()
                accountRestartPending = false
            }
            guard currentWork(epoch), !Task.isCancelled else { return }
            try? await backend.start()
            releaseHeldSoon()
        }
    }

    private static func name(_ state: Connection) -> String {
        switch state {
        case .ok: "ok"
        case .offline: "offline"
        case .retrying: "retrying"
        case .stalled: "stalled"
        case .away: "away"
        }
    }

    private static func name(_ outcome: TurnOutcome) -> String {
        switch outcome {
        case .completed: "completed"
        case .interrupted: "interrupted"
        case .failed: "failed"
        case .authFailed: "auth-failed"
        case .limited: "limited"
        case .slept: "slept"
        }
    }

    private func watchNetwork() {
        networkObserver = NotificationCenter.default.addObserver(forName: services.networkChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.networkMoved() }
        }
    }

    func networkMoved() {
        if status.isRunning, !waitingForNetwork { dispatch(.connection(!services.isOnline ? .offline : cliRetrying ? .retrying(attempt: nil, of: nil) : .ok)) }
    }

    package func close(reason: String = "tab closed") {
        onDraftChanged = nil
        onWorkChanged = nil
        if !closed, backend != nil { SessionLog.shared.closing(provider.id, chat: sessionId, reason: reason) }
        if let networkObserver { NotificationCenter.default.removeObserver(networkObserver) }
        networkObserver = nil
        if !closed, !waitingOrder.isEmpty, returnsToComposer == nil {
            keepWaitingOnClose(waitingOrder.compactMap { id in waiting[id].map { (id, $0.text, $0.files, $0.at) } })
        }
        closed = true
        onReminderChanged = nil
        onOpenerChanged = nil
        rollbackOrphans = []
        reminders.changed(self)
        restTimer?.cancel()
        restTimer = nil
        engine.close()
        transcriptView.sending(false)
        waitingForNetwork = false
        endWatch()
        cancelContinue()
        engine.shutDown()
        services.closed(self)
    }

    package var composerDraft: ChatDraft {
        ChatDraft(provider: provider.id, folder: folder, text: draft, command: command.map(ChatDraft.Command.init),
                  attachmentURLs: attachments.compactMap(\.url))
    }

    package func composerDraftChanged() {
        if !restoringComposerDraft { onDraftChanged?() }
        guard !restoringComposerDraft, !draft.isEmpty else { return }
        if resting { wake() } else { lastActive = .now }
    }

    package var canSend: Bool {
        !accountRestartPending
            && (command != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    package nonisolated static func message(command: SlashCommand?, draft: String) -> String {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let command else { return text }
        return text.isEmpty ? "/\(command.name)" : "/\(command.name) \(text)"
    }

    package nonisolated static func split(_ text: String, commands: [SlashCommand]) -> (command: SlashCommand?, draft: String) {
        guard text.hasPrefix("/") else { return (nil, text) }
        let name = text.dropFirst().prefix { !$0.isWhitespace }
        guard let command = commands.first(where: { $0.kind == .command && $0.name == name }) else { return (nil, text) }
        return (command, String(text.dropFirst(1 + name.count).drop(while: \.isWhitespace)))
    }

    package func restoreDraft(_ text: String, commands: [SlashCommand]) {
        (command, draft) = Self.split(text, commands: commands)
    }

    package func send(queue: Bool = false) {
        guard !closed, !accountRestartPending else { return }
        let text = Self.message(command: command, draft: draft)
        let sent = attachments
        guard !text.isEmpty || !sent.isEmpty, !heldHere() else { return }
        if !queue { arsenalOwnerTyped() }
        clearReminder()
        opener = nil
        rollbackOrphans = []
        restoreOffer = nil
        if let name = typedRename(text, files: !sent.isEmpty) {
            if !name.isEmpty {
                (draft, command) = ("", nil)
            } else if command == nil {
                draft = "/\(SlashCommand.rename.name) "
            } else {
                draft = ""
            }
            renameTyped(name)
            return
        }
        if sent.isEmpty, let typed = Self.typedControl(text) {
            (draft, command) = ("", nil)
            controlTyped(typed)
            return
        }
        if queue, !sent.isEmpty || Self.compactCommand(text) == nil {
            draft = ""
            command = nil
            attachments = []
            queueSend(text, files: sent)
            return
        }
        if context.compacting {
            guard !sent.isEmpty || Self.compactCommand(text) == nil else { return }
            draft = ""
            command = nil
            attachments = []
            holdForCompaction(text, sent)
            return
        }
        if sent.isEmpty, let instructions = Self.compactCommand(text) {
            guard canCompact else { return }
            draft = ""
            command = nil
            showCompactRow(text)
            compact(instructions: instructions)
            return
        }
        draft = ""
        command = nil
        attachments = []
        cancelContinue()
        deliver(text, sent)
    }

    @discardableResult
    package func sendFromLink(
        _ text: String, files: [URL] = [], note: String? = nil, giveBack: Bool = true, id: String? = nil,
        started: (@MainActor (Error?) -> Void)? = nil, done: (@MainActor (Result<Bool, Error>) -> Void)? = nil
    ) -> Bool {
        guard !closed, !accountRestartPending, !refusedHeld(done) else { return false }
        arsenalNewMessage()
        restoreOffer = nil
        if let name = typedRename(text, files: !files.isEmpty) {
            renameTyped(name)
            done?(.success(false))
            return true
        }
        if files.isEmpty, let typed = Self.typedControl(text) {
            controlTyped(typed)
            done?(.success(false))
            return true
        }
        let sent = services.attachments(files)
        if context.compacting {
            guard !sent.isEmpty || Self.compactCommand(text) == nil else { return false }
            holdForCompaction(text, sent, id: id)
            done?(.success(true))
            return true
        }
        if sent.isEmpty, let instructions = Self.compactCommand(text) {
            guard canCompact else { return false }
            showCompactRow(text)
            compact(instructions: instructions)
            done?(.success(true))
            return true
        }
        cancelContinue()
        deliver(text, sent, id: id, note: note, giveBack: giveBack, started: started, done: done)
        return true
    }

    package func sendForwarded(
        _ text: String, files: [URL], queued: String?, id: String?, done: @escaping @MainActor (Result<Bool, Error>) -> Void
    ) {
        guard !closed, !accountRestartPending, heldLine == nil else { return done(.failure(CallRefusal(heldLine ?? "The chat can't take a message right now."))) }
        cancelContinue()
        deliver(text, services.attachments(files), id: id, queued: .some(queued), done: done)
    }

    private func showCompactRow(_ text: String) {
        let id = UUID().uuidString.lowercased()
        let message = ChatEvent.userMessage(text: text, attachments: [], id: id)
        if awaitingHistory { hold(message) } else { dispatch(message) }
        let backend = connect()
        Task { await backend.keepRow(text, id: id) }
    }

    package func showSent(_ text: String, id: String) {
        let message = ChatEvent.userMessage(text: text, attachments: [], id: id)
        if awaitingHistory { hold(message) } else { dispatch(message) }
    }

    package var queuedCount: Int { waitingOrder.count }

    func deliver(
        _ text: String, _ sent: [Attachment], id given: String? = nil, queued forced: String?? = nil, note: String? = nil,
        giveBack: Bool = true, held: HeldSend? = nil, started: (@MainActor (Error?) -> Void)? = nil,
        done: (@MainActor (Result<Bool, Error>) -> Void)? = nil
    ) {
        let done = done.map(CallOnce.init)
        guard !closed, !accountRestartPending else {
            if let held { heldFailed(held) }
            done?(.failure(CallRefusal("The chat can't take a message right now.")))
            return
        }
        noteActive()
        if rollingBack {
            heldForRollback.append(HeldMessage(text: text, files: sent, id: given, queued: forced, note: note))
            transcriptView.sending(true)
            done?(.success(true))
            return
        }
        interruptedByAccount = false
        interruptedForResources = false
        relaunchIfDue()
        let epoch = workEpoch
        if networkObserver == nil { watchNetwork() }
        if text == "/plan" && sent.isEmpty && provider.planToggle != nil {
            setPlanMode(!controls.planMode)
            done?(.success(false))
            return
        }
        approvals.offerImplementPlan = false
        let id = given ?? UUID().uuidString.lowercased()
        let queued = forced ?? (status.isRunning ? id : nil)
        let shown = sent.map(SentAttachment.init)
        let message: ChatEvent =
            queued.map { .messageQueued(id: $0, text: text, attachments: shown) }
            ?? .userMessage(text: text, attachments: shown, id: id)
        if let queued {
            waiting[queued] = (text, sent, held?.at ?? Date())
            waitingOrder.append(queued)
        } else {
            noteSending(HeldSend(
                id: id, text: text, files: sent.compactMap { $0.url?.path }, sender: held?.sender, reportTo: held?.reportTo, note: note,
                at: held?.at ?? Date()))
        }
        let dropped = { [self] in sendDropped(id, text, sent, queued: queued, held: held, giveBack: giveBack, done: done, current: currentWork(epoch)) }
        if awaitingHistory { hold(message) } else { dispatch(message) }
        status.setRunning(true)
        if queued == nil { transcriptView.sending(true) }
        startWatchdog()
        let backend = connect()
        engine.chain(after: engine.sending, epoch) { [self] in
            do {
                if let error = await launchCLI() {
                    started?(error)
                    done?(.failure(error))
                    if queued == nil { sendSettled(id, keep: closed) }
                    guard currentWork(epoch), !Task.isCancelled else { return }
                    if let queued {
                        dispatch(.queuedMessage(id: queued, .dropped))
                    } else {
                        transcriptView.sending(false)
                        status.setRunning(false)
                        if let held { heldFailed(held) } else if giveBack { giveBackToComposer(text, sent, id: id) }
                    }
                    fail("Not sent: \(provider.name) didn't start (\(Self.reason(error))). " + Self.unsentLine(queued: queued != nil || held != nil, giveBack: giveBack))
                    return
                }
                started?(nil)
                guard currentWork(epoch), !Task.isCancelled else { return dropped() }
                if queued == nil, !services.isOnline {
                    dispatch(.notice("Offline: this sends when the network is back"))
                    waitingForNetwork = true
                    await services.online()
                    guard currentWork(epoch) else { return dropped() }
                    waitingForNetwork = false
                    if Task.isCancelled {
                        dispatch(.notice("Not sent: stopped while offline"))
                        return dropped()
                    }
                }
                guard currentWork(epoch), !Task.isCancelled else { return dropped() }
                var notes = note.map { [$0] } ?? []
                if let guardNote = self.guardNote {
                    notes.insert(guardNote, at: 0)
                    self.guardNote = nil
                }
                if services.agentTools, arsenal != arsenalTold {
                    arsenalTold = arsenal
                    notes.insert(KoreReach.note(tier: arsenal?.title, chat: self.shortID), at: 0)
                } else if let line = services.tierNote(self) {
                    notes.insert(line, at: 0)
                }
                if !notes.isEmpty { backend.noteNextTurn(notes.joined(separator: "\n")) }
                if queued == nil { sendSettled(id, keep: false) }
                let turn = try await backend.send(text, files: Attachments.files(sent), queued: queued, id: id)
                done?(.success(turn))
                if let key = fork?.id { KoreForks.shared.sent(cli: provider.id, key: key) }
                guard currentWork(epoch), !Task.isCancelled else { return }
                if !turn, queued == nil {
                    transcriptView.sending(false)
                    status.setRunning(false)
                }
            } catch {
                done?(.failure(error))
                guard currentWork(epoch), !Task.isCancelled else { return }
                if let queued {
                    dispatch(.queuedMessage(id: queued, .dropped))
                    fail(Self.reason(error))
                } else {
                    transcriptView.sending(false)
                    status.setRunning(false)
                    if let held { heldFailed(held) } else if giveBack { giveBackToComposer(text, sent, id: id) }
                    fail("Not sent: \(Self.reason(error)). " + Self.unsentLine(queued: held != nil, giveBack: giveBack))
                }
            }
        }
    }

    private static func unsentLine(queued: Bool, giveBack: Bool) -> String {
        queued ? "It stays queued." : giveBack ? "The message is back in the composer." : "The chat that sent it was told."
    }

    package var awakeWork: Int {
        guard !closed else { return 0 }
        return (isBusy ? 1 : 0) + transcriptView.runningAgents.count
    }

    package func continueTurn() {
        cancelContinue()
        deliver("Continue", [])
    }

    package func cancelContinue() {
        if let waiting = sendsAtReset {
            sendsAtReset = nil
            if draft.isEmpty, attachments.isEmpty, command == nil {
                (command, draft, attachments) = (waiting.command, waiting.draft, waiting.attachments)
            }
            releaseAwakeForReset()
        }
        continuation.cancel()
    }

    package var canSendAtReset: Bool {
        limitReset != nil && sendsAtReset == nil && !status.isRunning && !context.compacting && canSend
    }

    package func sendAtReset() {
        guard canSendAtReset, let reset = limitReset else { return }
        sendsAtReset = (command, draft, attachments, Date())
        draft = ""
        command = nil
        attachments = []
        if services.stayAwakeForReset() { awakeForReset = true }
        continuation.schedule(turn: reset.turn, at: reset.at)
        showContinuation(continuation.pending)
    }

    private func releaseAwakeForReset() {
        guard awakeForReset else { return }
        awakeForReset = false
        services.releaseAwake(besides: self)
    }

    private func makeContinuation() -> LimitContinuation {
        let continuation = LimitContinuation(clock: services.awakeClock ?? SystemClock())
        continuation.read = { [weak self] in
            guard let self, !closed, !accountRestartPending else { return nil }
            return try? await self.connect().usage()
        }
        continuation.send = { [weak self] in
            guard let self, !closed else { return }
            guard !accountRestartPending else { cancelContinue(); return }
            if let waiting = sendsAtReset {
                sendsAtReset = nil
                deliver(Self.message(command: waiting.command, draft: waiting.draft), waiting.attachments)
            } else {
                deliver("Continue", [])
            }
        }
        continuation.changed = { [weak self] pending in self?.showContinuation(pending) }
        return continuation
    }

    private func showContinuation(_ pending: LimitContinuation.Pending?) {
        continuesAt = pending?.at
        let message = sendsAtReset.map { Self.message(command: $0.command, draft: $0.draft) }
        transcriptView.continues(turn: pending?.turn, at: pending?.at, sends: pending == nil ? nil : message)
    }

    private func continueAfterLimit(_ event: ChatEvent) {
        noteLimitReset(event)
        guard case .turnFinished(let id, .limited(_, let resetsAt), _) = event,
            services.stayingAwake, let turn = id ?? turnBegan?.id
        else { return }
        continuation.schedule(turn: turn, at: resetsAt)
    }

    private func noteLimitReset(_ event: ChatEvent) {
        switch event {
        case .turnStarted:
            if limitReset != nil { limitReset = nil }
        case .turnFinished(let id, .limited(_, let resetsAt), _):
            guard let turn = id ?? turnBegan?.id else { return }
            if let resetsAt {
                limitReset = (turn, resetsAt)
                return
            }
            let epoch = workEpoch
            Task { [weak self] in
                guard let self, let reading = try? await connect().usage(),
                    currentWork(epoch), case .limited(let until?) = reading.limits?.blocked(now: Date()), !status.isRunning
                else { return }
                limitReset = (turn, until)
            }
        case .turnFinished:
            if sendsAtReset == nil, continuation.pending == nil { releaseAwakeForReset() }
        default:
            break
        }
    }

    private func sleptOutcome(_ event: ChatEvent) -> ChatEvent {
        switch event {
        case .turnStarted(let id, _, let at):
            turnBegan = (id, at)
        case .turnFinished(let id, .failed(let said), let duration):
            let began = turnBegan
            turnBegan = nil
            if let began, id == nil || id == began.id, services.sleptThrough(since: began.at) {
                return .turnFinished(id, .slept(said), duration: duration)
            }
        case .turnFinished, .exited:
            turnBegan = nil
        default:
            break
        }
        return event
    }

    private func overflowOutcome(_ event: ChatEvent) -> ChatEvent {
        guard automatic, case .turnFinished(let id, .failed(let said), let duration) = event, ContextOverflow.matches(said) else { return event }
        guard !overflowRescued else { return .turnFinished(id, .failed(ContextOverflow.stillFull), duration: duration) }
        overflowRescued = true
        overflowDue = true
        SessionLog.shared.compaction(provider.id, chat: sessionId, "overflow")
        dispatch(.notice(ContextOverflow.line, isError: false))
        return .turnFinished(id, .completed, duration: duration)
    }

    private func stoppedCompaction(_ event: ChatEvent) -> ChatEvent {
        switch event {
        case .compactionFailed where stoppingCompaction:
            stoppingCompaction = false
            return .compactionStopped
        case .compacted, .compactionFailed, .compactionStopped, .exited:
            stoppingCompaction = false
        default:
            break
        }
        return event
    }

    static var stopWait: (Duration) async -> Void = { wait in _ = try? await Task.sleep(for: wait) }

    // Interrupt cancels a compaction: Claude says compact_result failed, Codex ends it before replacing history.
    @discardableResult package func stop(peer: Bool = false) -> Bool {
        guard isBusy || (!peer && (waitingForNetwork || transcriptView.pendingSendSince != nil)) else { return false }
        let unstarted = transcriptView.pendingSendSince != nil
        if context.compacting { stoppingCompaction = true }
        if !peer, transcriptView.pendingSendSince != nil {
            engine.cancelSending()
            transcriptView.sending(false)
        }
        if !peer, waitingForNetwork {
            engine.cancelSending()
            return true
        }
        (continueAfterCompaction, compactedInTurn) = (false, false)
        if !peer { (heldPaused, heldPausedPastStart) = (true, unstarted) }
        let backend = backend
        Task { await backend?.interrupt() }
        let (serial, epoch, stoppedAt) = (turnSerial, workEpoch, Date())
        stopFallback?.cancel()
        stopFallback = Task { [weak self] in
            await Self.stopWait(.seconds(5))
            guard let self, !Task.isCancelled, self.currentWork(epoch), self.isBusy, self.turnSerial == serial,
                  !(self.transcriptView.pendingSendSince.map { $0 >= stoppedAt } ?? false) else { return }
            SessionLog.shared.rescue(self.provider.id, chat: self.sessionId, action: "stop-unanswered")
            self.restartCLI(reason: "stop unanswered")
            if self.context.compacting { self.dispatch(.compactionStopped) }
        }
        return true
    }

    package var canCompact: Bool { status.sessionId != nil && !status.isRunning && !context.compacting && !rollingBack }

    package func compact(instructions: String = "", at point: Int? = nil, continues: Bool = false) {
        guard canCompact else { return }
        autoCompactDue = false
        stoppingCompaction = false
        continueAfterCompaction = continues || (point != nil && lastTurnCompleted)
        context.begin()
        transcriptView.compacting(true, at: point)
        let backend = connect()
        Task {
            do {
                try await backend.start()
            } catch {
                context.end()
                transcriptView.compacting(false)
                stoppingCompaction = false
                fail(Self.reason(error))
                sendHeldAfterCompaction()
                return
            }
            guard !stoppingCompaction else {
                dispatch(.compactionStopped)
                return
            }
            do {
                try await backend.compact(instructions: instructions)
            } catch {
                dispatch(.compactionFailed(Self.reason(error)))
            }
        }
    }

    package func setAutoCompact(_ point: Int?) {
        guard context.autoCompactAt != point || !ownAutoCompact else { return }
        context.autoCompactAt = point
        ownAutoCompact = true
        settingsChangedAt = Date()
        if let id = sessionId { compactMemory.remember(point, chat: id) }
        backend?.keepAutoCompact(point)
    }

    package func inheritAutoCompact(from original: Chat) {
        context.autoCompactAt = original.context.autoCompactAt
        ownAutoCompact = original.ownAutoCompact
    }

    package func startOn(model: String?, effort: String?, models: [ModelOption]) {
        if let model { launchModel = model }
        if let effort { launchEffort = effort }
        controls.carried(model: model, effort: effort, models: models)
    }

    @ObservationIgnored private(set) var openedAsFork = false

    package var showsContext: Bool { status.sessionId != nil || openedAsFork }

    package func seedForkContext(from original: Chat, filled: Bool) {
        openedAsFork = true
        if let usage = original.context.usage { context.seedFork(usage, filled: filled) }
    }

    private func autoCompactIfDue(_ event: ChatEvent) {
        switch event {
        case .turnStarted(_, let origin, _):
            if origin == .user && !context.compacting {
                inContinueTurn = continueSent
                continueSent = false
                if !inContinueTurn {
                    autoCompactDue = true
                    overflowRescued = false
                }
                compactedInTurn = false
            }
        case .compacted(_, _, let auto):
            autoCompactDue = false
            if auto == true, status.isRunning { compactedInTurn = true }
            if continueAfterCompaction, !status.isRunning { sendContinueAfterCompaction() }
        case .text, .toolStarted:
            compactedInTurn = false
        case .compactionStarted:
            autoCompactDue = false
            compactAfterTurn = false
        case .compactionFailed, .compactionStopped, .exited:
            autoCompactDue = false
            overflowDue = false
            if case .exited = event { compactAfterTurn = false }
            continueAfterCompaction = false
            compactedInTurn = false
        case .turnFinished(_, let outcome, _):
            if overflowDue {
                overflowDue = false
                compactedInTurn = false
                autoCompactDue = false
                if canCompact { compact(continues: true) }
                return
            }
            lastTurnCompleted = outcome == .completed && !context.compacting
            if continueAfterCompaction, !context.compacting {
                sendContinueAfterCompaction()
                return
            }
            let stoppedByCompaction = compactedInTurn && outcome == .completed && !inContinueTurn
            compactedInTurn = false
            if inContinueTurn { lastTurnCompleted = false }
            if compactAfterTurn, waiting.isEmpty {
                compactAfterTurn = false
                if canCompact { return compact() }
            }
            guard automatic else { return }
            if autoCompactDue, context.pastPoint, canCompact, waiting.isEmpty {
                compactAtPoint()
            } else if stoppedByCompaction, waiting.isEmpty {
                continueSent = true
                deliver("Continue", [])
            }
        case .contextUsage:
            guard automatic, autoCompactDue, context.pastPoint, canCompact, waiting.isEmpty else { return }
            compactAtPoint()
        default:
            break
        }
    }

    private func compactAtPoint() {
        if let point = context.autoCompactAt { compact(at: point) } else { compact(continues: lastTurnCompleted) }
    }

    private func sendContinueAfterCompaction() {
        continueAfterCompaction = false
        guard waiting.isEmpty, automatic else { return }
        continueSent = true
        deliver("Continue", [])
    }

    package nonisolated static func compactCommand(_ text: String) -> String? {
        let command = "/compact"
        guard text.hasPrefix(command), text.dropFirst(command.count).first.map(\.isWhitespace) ?? true else { return nil }
        return text.dropFirst(command.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package static func reason(_ error: Error) -> String {
        if let text = (error as? LocalizedError)?.errorDescription { return text }
        return type(of: error) is NSError.Type ? error.localizedDescription : String(describing: error)
    }

    package func loadAgentIfNeeded(_ id: String) {
        transcriptView.keepLane(of: id)
        guard transcriptView.needsHistory(id) else { return }
        let backend = connect()
        Task {
            try? await backend.start()
            let events = await backend.agentHistory(id)
            if !events.isEmpty { transcriptView.replaceLane(of: id, with: events) }
        }
    }

    package func forkStart(_ entry: TranscriptLog.Entry) async -> ForkStart? {
        do {
            return try await connect().fork(message: entry.source, text: entry.text)
        } catch {
            fail("Couldn't fork: \(error.localizedDescription)")
            return nil
        }
    }

    private func nextMessage(after answer: TranscriptLog.Entry) -> TranscriptLog.Entry? {
        let entries = transcriptView.entries
        return entries.firstIndex { $0.id == answer.id }.flatMap { index in
            entries[(index + 1)...].first { ($0.kind == .user || $0.kind == .peer) && !$0.inTurn }
        }
    }

    @ObservationIgnored private var rollingBack = false
    @ObservationIgnored private var heldForRollback: [HeldMessage] = []
    private struct HeldMessage {
        var text: String
        var files: [Attachment]
        var id: String?
        var queued: String??
        var note: String?
    }

    package var isRollingBack: Bool { rollingBack }
    package static let rollbackUnderway = "A rollback is already under way."
    package static let rollbackBusy = "A turn is running. Stop it, then go back."
    @ObservationIgnored private var heldForCompaction: [(id: String, text: String, files: [Attachment])] = []

    private func holdForCompaction(_ text: String, _ sent: [Attachment], id given: String? = nil) {
        cancelContinue()
        continueAfterCompaction = false
        let id = given ?? UUID().uuidString.lowercased()
        heldForCompaction.append((id, text, sent))
        let message = ChatEvent.messageQueued(id: id, text: text, attachments: sent.map(SentAttachment.init))
        if awaitingHistory { hold(message) } else { dispatch(message) }
    }

    var heldForCompactionCount: Int { heldForCompaction.count }

    private func sendHeldAfterCompaction(_ event: ChatEvent? = nil) {
        guard !heldForCompaction.isEmpty, !context.compacting, !status.isRunning else { return }
        if let event {
            switch event {
            case .compacted, .compactionFailed, .compactionStopped, .exited, .turnFinished: break
            default: return
            }
        }
        let held = heldForCompaction
        heldForCompaction = []
        for message in held { dispatch(.queuedMessage(id: message.id, .dropped)) }
        if closed || accountRestartPending {
            for message in held { holdAgain(id: message.id, text: message.text, files: message.files, at: Date()) }
            return
        }
        for message in held { deliver(message.text, message.files, id: message.id) }
    }

    package func rollBack(_ entry: TranscriptLog.Entry) {
        guard entry.isTurnMessage else { return }
        rollBack(to: entry, giveBack: entry.kind == .user)
    }

    package func rollBack(after answer: TranscriptLog.Entry) {
        if let next = nextMessage(after: answer) { rollBack(to: next, giveBack: false) }
    }

    private func rollBack(to entry: TranscriptLog.Entry, giveBack: Bool) {
        // One rollback at a time: a second would cut the CLI at one message while the history shows another.
        guard !rollingBack, !closed else { return }
        // A message taken mid-turn isn't a turn start: cutting there splits the turn (Claude) or drops it (Codex).
        guard entry.kind == .peer || (entry.kind == .user && !entry.inTurn) else { return }
        let files = transcriptView.chips(entry)
        let cut = turnsCut(from: entry)
        let stillDone = stillDoneLine(from: entry)
        rollingBack = true
        restoreOffer = nil
        Task {
            stop()
            for _ in 0..<60 where isBusy { try? await Task.sleep(for: .milliseconds(100)) }
            guard !isBusy else {
                endRollback()
                dispatch(.notice("Couldn't roll back: the turn is still stopping. Try again once it has.", isError: true))
                return
            }
            do {
                _ = try await cutBack(message: entry.source, text: entry.text)
                let offer = await offerRestore()
                dispatch(.notice(Self.rolledBack(offer)))
                restoreOfferNotice = offer == nil ? nil : transcriptView.entries.last { $0.kind == .notice && Self.offeredRollback($0.text) }?.id
                afterRollback(cut: cut, stillDone: stillDone)
                if giveBack { giveBackToComposer(entry.text, await services.reattach(files)) }
            } catch {
                fail("Couldn't roll back: \(Self.reason(error))")
            }
            endRollback()
        }
    }

    package func rollBackForwarded(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        guard !closed else { throw CallRefusal("The chat can't roll back right now.") }
        guard !rollingBack else { throw CallRefusal(Self.rollbackUnderway) }
        guard !isBusy else { throw CallRefusal(Self.rollbackBusy) }
        let cut = rollbackEntry(message: id, text: text).map(turnsCut) ?? []
        rollingBack = true
        defer { endRollback() }
        try await connect().start()
        let left = try await cutBack(message: id, text: text)
        afterRollback(cut: cut, stillDone: nil)
        return left
    }

    private func cutBack(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        let left = try await connect().rollback(message: id, text: text)
        adoptRollback(left.events, more: left.more)
        return left
    }

    func adoptRollback(_ events: [ChatEvent], more: Bool) {
        sinceReplay = []
        dispatch(.historyReplaced(events))
        dispatch(.earlierHistory(more))
        services.rolledBack(self, to: events, more: more)
    }

    private func resetConversation(to id: String) {
        sinceReplay = []
        dispatch(.historyReplaced([]))
        dispatch(.earlierHistory(false))
        services.rolledBack(self, to: [], more: false)
        dispatch(.sessionIdentified(id))
    }

    private func endRollback() {
        rollingBack = false
        let held = heldForRollback
        heldForRollback = []
        if !held.isEmpty, transcriptView.pendingSendSince != nil { transcriptView.sending(false) }
        for message in held { deliver(message.text, message.files, id: message.id, queued: message.queued, note: message.note) }
    }

    package func forkStart(after answer: TranscriptLog.Entry) async -> ForkStart? {
        let next = nextMessage(after: answer)
        do {
            let backend = connect()
            if let next { return try await backend.fork(message: next.source, text: next.text) }
            return try await backend.forkAtEnd()
        } catch {
            fail("Couldn't fork: \(error.localizedDescription)")
            return nil
        }
    }

    private func showBeforeCompaction(_ event: ChatEvent) {
        guard case .earlierHistory(true) = event, transcriptView.userTurns < 10 else { return }
        loadEarlierConversation()
    }

    @ObservationIgnored private var unloading = false

    package func unloadOld(opening: Bool = false) {
        guard !unloading, !closed, !rollingBack, !isBusy, !awaitingHistory, sinceReplay == nil, imported == nil, waitingOrder.isEmpty,
            let backend, let first = transcriptView.unloadPoint(opening: opening)
        else { return }
        unloading = true
        let store = transcriptView
        Task {
            defer { unloading = false }
            guard let point = await backend.unloadPoint(message: first.source, text: first.text), backend === self.backend, store === transcriptView,
                !closed, !rollingBack, !isBusy, store.unloadPoint(opening: opening)?.id == first.id
            else { return }
            backend.unloaded(to: point.earlier)
            store.unload(before: first.id, earlier: point.messages)
        }
    }

    package func loadEarlierConversation() {
        guard transcriptView.earlierAvailable, !transcriptView.loadingEarlier else { return }
        transcriptView.startLoadingEarlier()
        let backend = connect()
        Task {
            let page = await backend.earlier()
            transcriptView.prepend(page?.events ?? [], more: page?.more ?? transcriptView.mayHaveLeft)
            transcriptView.log.placeChips(arsenalRecord.chips)
        }
    }

    package func loadEarlier(turns: Int) async {
        guard transcriptView.earlierAvailable, !transcriptView.loadingEarlier else { return }
        transcriptView.startLoadingEarlier()
        let page = await connect().earlier(turns: turns)
        transcriptView.prepend(page?.events ?? [], more: page?.more ?? transcriptView.mayHaveLeft)
        transcriptView.log.placeChips(arsenalRecord.chips)
    }

    package func history(before cursor: String?, turns: Int) async -> HistoryPage? {
        guard !rollingBack, !closed, imported == nil else { return nil }
        return await connect().history(before: cursor, turns: turns)
    }

    package func historyHeld(from earlier: String) {
        backend?.unloaded(to: earlier)
    }

    package func readEarlierMessages() async {
        guard transcriptView.earlierAvailable else {
            transcriptView.earlierMessages([])
            return
        }
        transcriptView.earlierMessages(await connect().earlierMessages())
    }

    package func devQueue(_ text: String) {
        draft = text
        send()
    }

    private func restoreQueued(_ event: ChatEvent) {
        guard case .queuedMessage(let id, let delivery) = event, let message = waiting.removeValue(forKey: id) else { return }
        waitingOrder.removeAll { $0 == id }
        guard delivery == .dropped else { return }
        if let returnsToComposer, returnsToComposer(id, message.text) { return }
        holdAgain(id: id, text: message.text, files: message.files, at: message.at)
    }

    package func dropQueued() {
        for id in waitingOrder.reversed() { dispatch(.queuedMessage(id: id, .dropped)) }
        let held = heldForCompaction
        heldForCompaction = []
        for message in held.reversed() {
            dispatch(.queuedMessage(id: message.id, .dropped))
            if let returnsToComposer, returnsToComposer(message.id, message.text) { continue }
            holdAgain(id: message.id, text: message.text, files: message.files, at: Date())
        }
    }

    func giveBackToComposer(_ text: String, _ files: [Attachment], id: String? = nil) {
        if let returnsToComposer, returnsToComposer(id, text) { return }
        if command == nil, draft.isEmpty {
            restoreDraft(text, commands: controls.commands)
        } else if !text.isEmpty {
            draft = draft.isEmpty ? text : text + "\n" + draft
        }
        attachments = files + attachments
    }

    package func stopCommand(_ id: String) {
        guard let command = commands.command(id), command.canStop, !command.stopping, let backend else { return }
        dispatch(.commandChanged(id: id, .stopping))
        Task {
            do {
                try await backend.stopCommand(id)
            } catch {
                dispatch(.commandChanged(id: id, .actionFailed("Couldn't stop it: \(Self.reason(error))")))
            }
        }
    }

    func stopAllCommands() {
        for command in commands.stoppable { stopCommand(command.id) }
    }

    package func runInBackground(_ id: String) {
        guard let command = commands.command(id), command.canBackground, let backend else { return }
        Task {
            do {
                try await backend.backgroundCommand(id)
            } catch {
                dispatch(.commandChanged(id: id, .actionFailed("Couldn't move it to the background: \(Self.reason(error))")))
            }
        }
    }

    package func commandTail(_ id: String, lines: Int = 40, maxBytes: UInt64 = 256 * 1024) async -> OutputTail? {
        guard let command = commands.command(id) else { return nil }
        switch command.output {
        case .stream:
            return OutputTail(lines: commands.streamedTail(id, lines: lines, maxBytes: Int(clamping: maxBytes)), modified: command.lastOutputAt)
        case .file(let path):
            let file = URL(fileURLWithPath: path)
            if let tail = await Task.detached(priority: .utility, operation: { OutputTail.read(file, lines: lines, maxBytes: maxBytes) }).value { return tail }
            fallthrough
        case .none:
            guard command.isLive, let text = await backend?.commandOutput(id) else { return nil }
            return OutputTail(lines: OutputTail.lines(of: text, count: lines))
        }
    }

    package func followCommand(_ id: String, _ follower: OutputFollower) async -> (OutputFollower, OutputFollower.Step)? {
        guard let command = commands.command(id) else { return nil }
        switch command.output {
        case .stream:
            var follower = follower
            guard let step = commands.followStream(id, &follower) else { return (follower, .none) }
            return (follower, step)
        case .file(let path):
            let file = URL(fileURLWithPath: path)
            return await Task.detached(priority: .utility) {
                var follower = follower
                return follower.read(file).map { (follower, $0) }
            }.value
        case .none:
            return nil
        }
    }

    package var claudeSettingsFile: URL {
        var environment = CLIProfiles.environment
        if let own = try? launchEnvironment?() { environment.merge(own) { $1 } }
        return ClaudeAskSettings.file(environment: environment)
    }

    package func watchCommands(_ closely: Bool) {
        let backend = backend
        Task { await backend?.watchCommands(closely) }
    }

    package func stopAgent(_ id: String) {
        let backend = backend
        Task { await backend?.stopAgent(id) }
    }

    private func noteAgentModeChange(_ event: ChatEvent) {
        let source: ModeSource
        switch event {
        case .modeChanged(let change): source = change.source
        case .planModeChanged(let change): source = change.source
        default: return
        }
        guard case .agent(_, let agent) = source else { return }
        controls.changedBy = agent.sub.flatMap { transcriptView.agent($0)?.name } ?? provider.name
        controls.agentChangeSeq &+= 1
    }

    @ObservationIgnored package private(set) var modeCeiling: Int?

    package func setModeCeiling(_ level: Int?) {
        modeCeiling = level
        if let id = status.sessionId { ModeCeilings.put(level, for: id) }
        backend?.setModeCeiling(level)
    }

    @ObservationIgnored package private(set) var modeMost: String?

    package func setModeMost(_ id: String?) {
        modeMost = id
        backend?.setModeMost(id)
    }

    package func raiseCeiling(to id: String) -> Int? {
        let before = modeCeiling
        if provider.held(id, under: before) != id { setModeCeiling(provider.ceiling(picking: id)) }
        return before
    }

    package func setMode(_ picked: String, remember: Bool = true, raises: Bool = true) {
        let id = raises ? picked : provider.held(picked, under: modeCeiling, most: modeMost)
        let ceiling = raises ? raiseCeiling(to: id) : modeCeiling
        if raises, let most = modeMost, provider.held(id, under: nil, most: most) != id { setModeMost(nil) }
        controls.changedBy = nil
        settingsChangedAt = Date()
        if modeInEffect == nil { modeInEffect = controls.mode }
        controls.mode = id
        arsenalFollowMode()
        allowWaitingInPlan()
        modePicks &+= 1
        let pick = modePicks
        let before = modeChanging
        let backend = backend
        modeChanging = Task { [weak self] in
            await before?.value
            guard let self, pick == self.modePicks else { return }
            do {
                try await backend?.setMode(id)
                self.modeInEffect = id
                if remember { self.controls.remember(id) }
            } catch {
                if pick == self.modePicks, let back = self.modeInEffect { self.controls.mode = back }
                if pick == self.modePicks, self.modeCeiling != ceiling { self.setModeCeiling(ceiling) }
                self.fail("Couldn't switch mode: \(error)")
            }
            if pick == self.modePicks {
                self.modeInEffect = nil
                self.modeChanging = nil
            }
        }
    }

    @ObservationIgnored private var modeChanging: Task<Void, Never>?
    @ObservationIgnored private var modePicks = 0
    @ObservationIgnored private var modeInEffect: String?

    func modeSettled() async {
        while let changing = modeChanging { await changing.value }
    }

    package func note(_ text: String) { dispatch(.notice(text)) }

    private func arsenalFollowMode() {
        if arsenal != nil || arsenalWaiting { services.arsenalFollowMode(self) }
    }

    package func setPlanMode(_ on: Bool) {
        controls.changedBy = nil
        settingsChangedAt = Date()
        controls.planMode = on
        let backend = backend
        Task { await backend?.setPlanMode(on) }
        allowWaitingInPlan()
    }

    package func setPlanAllow(_ on: Bool) {
        controls.planAllow = on
        settingsChangedAt = Date()
        services.log("plan-allow", ["cli": provider.id, "chat": status.sessionId, "on": on ? "yes" : "no"])
        if let backend, backend.keepsPlanAllow { return backend.keepPlanAllow(on) }
        if let id = status.sessionId { controls.keepPlanAllow(chat: id) }
        allowWaitingInPlan()
    }

    private func allowWaitingInPlan() {
        for ask in approvals.pending where autoAllows(ask) && railStop(ask) == nil { autoAllow(ask) }
    }

    private func railStop(_ ask: Approval) -> PlanAllowRails.Stop? { PlanAllowRails.stop(ask, cwd: folder.path, helper: isHelper) }

    private func autoAllows(_ ask: Approval) -> Bool { controls.autoAllows(ask, railed: railStop(ask) != nil) && !(backend?.keepsPlanAllow ?? false) }

    private func autoAllow(_ ask: Approval) {
        answer(ask, .allow)
        ownTap?(.approvalWithdrawn(ask.id))
    }

    private func noteModelList(_ event: ChatEvent) {
        switch event {
        case .controlsLoaded(let loaded):
            ModelCatalog.shared.started(self, cli: modelCLI, models: loaded.models)
        case .turnFinished:
            guard let backend else { return }
            ModelCatalog.shared.turnEnded(self, cli: modelCLI) { [weak backend] in await backend?.listModels() }
        default: break
        }
    }

    private func dropUnofferedMode(_ event: ChatEvent) {
        guard case .controlsLoaded = event, resume == nil, !controls.modeOffered,
            !provider.modes.contains(where: { $0.id == controls.mode && !$0.listed })
        else { return }
        setMode(provider.modes[0].id, remember: false)
    }

    package func cycleMode() {
        switch provider.nextMode(controls.mode, controls.planMode, controls.availableModes) {
        case .mode(let next): setMode(next)
        case .togglePlan: setPlanMode(!controls.planMode)
        }
    }

    package func implementPlan() {
        setPlanMode(false)
        draft = "Implement the plan."
        send()
    }

    package func stayInPlanMode() {
        approvals.offerImplementPlan = false
    }

    package func setModel(_ option: ModelOption) {
        controls.modelId = option.id
        if backend == nil { launchModel = option.id }
        settingsChangedAt = Date()
        let level = EffortScale.fallback(controls.effort, offered: option.efforts, scale: controls.effortScale)
        if let level, level != controls.effort { setEffort(level) }
        let backend = backend
        Task {
            do {
                try await backend?.setModel(option.id)
            } catch {
                fail("Couldn't switch model: \(error)")
            }
        }
    }

    package func setEffort(_ level: String) {
        controls.effort = level
        if backend == nil { launchEffort = level }
        settingsChangedAt = Date()
        let backend = backend
        Task { await backend?.setEffort(level) }
    }

    package func setFastMode(_ on: Bool) {
        guard controls.fastModeEnabled, let backend else { return }
        let previous = controls.fastMode
        settingsChangedAt = Date()
        controls.fastChanging = true
        controls.fastMode = on
        services.log("fast-mode", ["cli": provider.id, "chat": status.sessionId, "on": on ? "yes" : "no"])
        Task {
            defer { controls.fastChanging = false }
            do {
                if resting { wake(); try await backend.start() }
                try await backend.setFastMode(on)
                launchFastMode = on
            } catch {
                controls.fastMode = previous
                fail("Couldn't switch fast mode: \(error)")
            }
        }
    }

    package func setRemoteControl(_ on: Bool) {
        guard !controls.remoteChanging, !on || controls.remoteUnavailable == nil else { return }
        controls.remoteChanging = true
        services.log("remote-control", ["cli": provider.id, "chat": status.sessionId, "on": on ? "yes" : "no"])
        let backend = connect()
        Task {
            defer { controls.remoteChanging = false }
            do {
                try await backend.setRemoteControl(on)
            } catch {
                fail("Couldn't turn \(on ? "on" : "off") remote control: \(error.localizedDescription)")
            }
        }
    }

    package func answer(_ approval: Approval, _ decision: Decision) {
        if approval.held != nil { return answerHeld(approval, allow: !Self.denies(decision), by: nil) }
        if approval.allowNote != nil, !Self.denies(decision) { return }
        if case .allowAlways = decision {
            alwaysAllowed = true
            services.alwaysKept(self)
        }
        if case .approvePlan(autoAcceptEdits: true) = decision { _ = raiseCeiling(to: "acceptEdits") }
        approvals.remove(approval.id)
        transcriptView.approvalSettled(approval.id)
        if case .deny = decision { transcriptView.actionDenied() }
        let backend = backend
        if let retry = approval.retryMessage, Self.retries(approval, decision), backend?.followsUpThere != true {
            Task {
                await backend?.respond(to: approval.id, decision)
                if !self.status.isRunning { self.sendFromLink(retry) }
            }
            return
        }
        Task { await backend?.respond(to: approval.id, decision) }
    }

    package func answerHeld(_ approval: Approval, allow: Bool, by: String?) {
        if allow, approval.allowNote != nil { return }
        approvals.remove(approval.id)
        transcriptView.approvalSettled(approval.id)
        let backend = backend
        Task { await backend?.answerHeld(allow: allow, by: by) }
    }

    private static func retries(_ approval: Approval, _ decision: Decision) -> Bool {
        if case .allow = decision { return true }
        if case .allowAlways = decision { return approval.id.hasPrefix(ClaudeAutoStops.idPrefix) }
        return false
    }

    private static func denies(_ decision: Decision) -> Bool {
        if case .deny = decision { return true }
        return false
    }

    package var peerAddress: String? { backend?.peerAddress }
}

extension SentAttachment {
    package init(_ attachment: Attachment) {
        let image: Data? = nil
        self.init(name: attachment.name, kind: attachment.kind, url: attachment.url, image: image)
    }
}

extension Chat: ModelListHolder {
    package var modelCLI: String { services.modelScope.map { provider.id + "@" + $0 } ?? provider.id }
    package func listModels(_ models: [ModelOption]) { controls.listModels(models) }
}

struct CallRefusal: LocalizedError, CustomStringConvertible {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
    package var description: String { message }
}
