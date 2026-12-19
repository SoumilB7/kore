import Foundation
import KoreCore
#if canImport(os)
import os
#endif

@MainActor
final class CodexBackend: ChatBackend {
    package let events: AsyncStream<ChatEvent>
    private let sink: AsyncStream<ChatEvent>.Continuation
    private var options: BackendOptions
    private let translator: CodexTranslator
    private var session: CodexSession?
    private var starting: Task<Void, any Error>?
    private var opening: Task<CodexSession, any Error>?
    private var accountClosing: Task<Bool, Never>?
    private var accountBlocked = false
    private var pendingShutdown: PendingCLIShutdown?
    private var observed: Set<String> = []
    private var pump: Task<Void, Never>?
    private var replayPending: Bool
    private var resumeId: String?
    private var forkAt: String?
    private var mayTitle: Bool
    private var titlePrompt: String?
    private var titlePromptText: String?
    private var titleModel: String?
    private var earlierFrom: String?
    private var rollout: CodexRolloutReader?
    private var follows: [String: Task<Void, Never>] = [:]
    private static let pageTurns = 10
    private var launches = 0
    private var planAccount: String?
    // Codex writes a thread's rollout only with its first turn; before that there is nothing to resume.
    private var unwritten = false
    private var rolloutPath: String?
    private var refused: (any Error)?
    private var customName: String?
    private let log = SessionLog.shared
    #if canImport(os)
    private static let log = Logger(subsystem: "Kore", category: "codex")
    #endif
    private var terminalPoll: Task<Void, Never>?
    private var terminalPollStep = 0
    private var terminalPollRun = 0
    static let pollBackoff: [Int] = [10, 30, 60, 120]
    private var watching = false
    private var fastTiers: [String: String] = [:]
    private var fastReported: Bool?

    package var sessionId: String? { translator.threadId ?? resumeId }

    package init(_ options: BackendOptions, translator: CodexTranslator? = nil) {
        self.options = options
        (events, sink) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        self.translator = translator ?? CodexTranslator(folder: options.folder)
        self.translator.planMode = options.planMode
        replayPending = options.resume != nil
        resumeId = options.resume?.id
        forkAt = options.fork?.at
        mayTitle = options.resume == nil && options.fork == nil
    }

    package func start() async throws {
        if let accountClosing, !(await accountClosing.value) { throw CodexAppServer.Failure.notRunning }
        guard !accountBlocked else { throw CodexAppServer.Failure.notRunning }
        if session != nil { return }
        if let starting { return try await starting.value }
        if let refused { throw refused }
        let task = Task { try await launch() }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    private func launch() async throws {
        try Task.checkCancellation()
        launches += 1
        options.mode = ProviderDescriptor.codex.held(options.mode, under: options.modeCeiling, most: options.modeMost)
        planAccount = nil
        let fresh = unwritten && forkAt == nil && !CodexSession.rolloutExists(rolloutPath)
        let resume = fresh ? nil : sessionId
        let kind = fresh ? "fresh" : launches > 1 ? "again" : forkAt != nil ? "fork" : sessionId != nil ? "resume" : "new"
        var instructions: String?
        if let file = options.instructions { instructions = await Task.detached { HandoffWriters.instructionText(file) }.value }
        let session: CodexSession
        do {
            try Task.checkCancellation()
            var launch = CodexSession.Options(
                cwd: options.folder, model: options.model, effort: options.effort,
                permissions: CodexSession.Permissions(rawValue: options.mode) ?? .askForApproval,
                plan: options.planMode, resume: resume, forkAt: forkAt, developerInstructions: instructions,
                environment: (options.agentPass.map { KoreReach.variables(pass: $0, server: options.agentServer ?? KoreReach.mac) } ?? [:])
                    .merging(options.guardVariables) { $1 })
            launch.untrusted = options.restricted?() ?? false
            if let model = options.model { launch.compactWindow = await Task.detached { CodexModelWindow.window(for: model) }.value }
            if options.agentPass != nil {
                let server = options.agentServer ?? KoreReach.mac
                launch.serverArguments = KoreReach.codexArguments(server)
                launch.pathFirst = server.pathFolder
                launch.developerInstructions = KoreReach.instructions(with: instructions, server)
            }
            // Wait for the previous Kore's app-server to exit before resuming: two processes on one thread corrupt it.
            let task = Task { [log] in
                if let resume { log.waitedOut("codex", chat: resume, try await LastKore.shared.value.gone()) }
                return try await CodexSession.launch(launch)
            }
            opening = task
            session = try await task.value
        } catch {
            if let pending = error as? PendingCLIShutdown {
                pendingShutdown = pending
                accountBlocked = true
            }
            log.startFailed("codex", chat: sessionId, launch: kind, error: error)
            throw error
        }
        let thread = await session.threadId
        log.started("codex", chat: sessionId ?? (thread.isEmpty ? nil : thread), pid: await session.process.id, launch: kind)
        let noted = thread.isEmpty ? sessionId : thread
        KoreSessions.shared.record(cli: "codex", session: noted, folder: options.folder, launch: kind)
        let launched = launches
        Task { [weak self, folder = options.folder] in
            let account = PlanSnapshot.account(email: await session.accountEmail())
            guard let self, self.launches == launched, let account else { return }
            self.planAccount = account
            KoreSessions.shared.record(cli: "codex", session: noted, folder: folder, launch: kind, account: account)
        }
        let began = ContinuousClock.now
        if replayPending { log.replayStart("codex", chat: sessionId, read: "thread") }
        let newest: (turns: [JSONValue], earlier: String?)?
        do {
            newest = try await open(session, page: replayPending ? Self.pageTurns : nil)
        } catch {
            log.startFailed("codex", chat: resume, launch: kind, error: error)
            await session.close()
            if resume != nil, forkAt == nil, case CodexAppServer.Failure.rpc = error { refused = error }
            throw error
        }
        rolloutPath = await session.rolloutPath
        let replaced = await session.startedFresh
        if replaced { log.relaunch("codex", chat: resume, reason: "no rollout to resume, new thread") }
        if resume == nil && forkAt == nil || replaced { unwritten = true }
        if fresh || replaced, let customName {
            mayTitle = true
            titlePrompt = customName
        }
        if forkAt != nil {
            forkAt = nil
            resumeId = await session.threadId
            if let title = options.forkTitle { try? await session.rename(title) }
        }
        if replayPending {
            replayPending = false
            earlierFrom = newest?.earlier
            rollout = await session.rolloutPath.map(CodexRolloutReader.init)
            var replayed = await replay(newest?.turns ?? [], session)
            var held: [ChatEvent] = []
            if let ended = replayed.carried.mode, ProviderDescriptor.codex.held(ended, under: options.modeCeiling, most: options.modeMost) != ended, case let mode = options.mode {
                replayed.carried.mode = mode
                held = [.modeChanged(ModeChange(mode: mode, previous: ended, source: .session, at: .now))]
            }
            translator.adopt(replayed.carried)
            if let mode = replayed.carried.mode, let permissions = CodexSession.Permissions(rawValue: mode) {
                options.mode = mode
                await session.setPermissions(permissions)
            }
            if replayed.carried.planKnown {
                options.planMode = replayed.carried.planMode
                await session.setPlanMode(replayed.carried.planMode)
            }
            yield(.replayed(replayed.events + held))
            yield(.earlierHistory(earlierFrom != nil))
            log.replayEnd(
                "codex", chat: sessionId, read: "thread", lines: newest?.turns.count ?? 0, bytes: nil,
                ms: ClaudeBackend.ms(ContinuousClock.now - began))
            settleUnfinished()
        }
        if Task.isCancelled {
            if !(await session.close(waiting: .seconds(6))) { accountBlocked = true }
            throw CancellationError()
        }
        self.session = session
        options.started?()
        opening = nil
        pump = Task {
            for await event in session.events {
                let unseen = self.translator.unseenAgents(in: event)
                if !unseen.isEmpty { self.translator.agentThreads.merge(await session.agentThreads(unseen)) { _, new in new } }
                self.handle(event)
            }
        }
        let controls = await controls(session)
        fastReported = nil
        yield(.controlsLoaded(controls))
        await settleFastMode(session, model: controls.model)
        remoteUp = false
        if remoteWanted { linkRemote(session) }
    }

    private func fastTier(_ model: String?) -> String? { model.flatMap { fastTiers[$0] } }

    private func settleFastMode(_ session: CodexSession, model: String?) async {
        var tier = await session.serviceTier
        if options.fastMode != nil || isFast(tier) {
            let wanted = options.fastMode ?? true
            let want = wanted ? fastTier(model) : nil
            if tier != want {
                do {
                    try await session.setServiceTier(want)
                    tier = want
                } catch {
                    yield(.notice("Couldn't restore fast mode: \(error.localizedDescription)", isError: true))
                }
            }
        }
        reportFast(tier)
    }

    private func isFast(_ tier: String?) -> Bool { tier.map(Set(fastTiers.values).contains) ?? false }

    private func reportFast(_ tier: String?) {
        let on = isFast(tier)
        guard on != fastReported else { return }
        fastReported = on
        yield(.fastModeChanged(FastModeReport(on: on, offered: true)))
    }

    private var remoteWanted = false
    private var remoteUp = false
    private var remotePlace: String?
    private var remoteCode: String?

    package func setRemoteControl(_ on: Bool) async throws {
        if on { try await start() }
        guard let session else {
            remoteOff()
            return
        }
        if on {
            remoteWanted = true
            translator.remoteActive = true
            yield(.remoteControl(RemoteControl(state: .connecting, place: remotePlace)))
            do {
                let answer = try await session.setRemoteControl(true)
                remoteStatus(answer["status"]?.string ?? "", serverName: answer["serverName"]?.string)
            } catch {
                remoteOff()
                throw error
            }
        } else {
            try await session.setRemoteControl(false)
            remoteOff()
        }
        log.remote("codex", chat: sessionId, on: on)
    }

    private func remoteOff() {
        remoteWanted = false
        remoteUp = false
        remoteCode = nil
        translator.remoteActive = false
        yield(.remoteControl(nil))
    }

    package func endRemoteForAccountChange() {
        guard remoteWanted else { return }
        remoteOff()
        yield(.notice(remoteEndedForAccount))
        log.remote("codex", chat: sessionId, on: false)
        if let session { Task { _ = try? await session.setRemoteControl(false) } }
    }

    private func linkRemote(_ session: CodexSession) {
        translator.remoteActive = true
        yield(.remoteControl(RemoteControl(state: .connecting, place: remotePlace)))
        Task {
            do {
                let answer = try await session.setRemoteControl(true)
                remoteStatus(answer["status"]?.string ?? "", serverName: answer["serverName"]?.string)
            } catch {
                remoteWanted = false
                translator.remoteActive = false
                yield(.remoteControl(RemoteControl(state: .failed(error.localizedDescription), place: remotePlace)))
            }
        }
    }

    private func remoteStatus(_ status: String, serverName: String?) {
        guard remoteWanted else { return }
        if let serverName, !serverName.isEmpty { remotePlace = serverName }
        switch status {
        case "connected":
            let first = !remoteUp
            remoteUp = true
            yield(.remoteControl(RemoteControl(state: .connected, place: remotePlace, code: remoteCode)))
            if first, remoteCode == nil { pairRemote() }
        case "errored":
            yield(.remoteControl(RemoteControl(state: .failed("the link failed"), place: remotePlace)))
        case "disabled":
            if remoteUp { remoteOff() }
        default:
            yield(.remoteControl(RemoteControl(state: .connecting, place: remotePlace)))
        }
    }

    private func pairRemote() {
        guard let session else { return }
        Task {
            guard let answer = try? await session.remoteControlPairing(),
                let code = answer["manualPairingCode"]?.string, remoteWanted
            else { return }
            remoteCode = code
            yield(.remoteControl(RemoteControl(state: .connected, place: remotePlace, code: code)))
            let until = answer["expiresAt"]?.double.map { Date(timeIntervalSince1970: $0) } ?? .now.addingTimeInterval(600)
            try? await Task.sleep(for: .seconds(max(1, until.timeIntervalSinceNow)))
            guard remoteCode == code else { return }
            remoteCode = nil
            if remoteWanted, remoteUp { yield(.remoteControl(RemoteControl(state: .connected, place: remotePlace))) }
        }
    }

    package func usage() async throws -> PlanReading {
        if let session, let reading = try? await session.planUsage() { return reading }
        return try await PlanUsage.codex()
    }

    package func koreShares(for reading: PlanReading) async -> KoreShares? {
        await Task.detached(priority: .utility) { await KoreUsage.shared.shares(for: reading, cli: "codex") }.value
    }

    package func useReset(credit: String?, attempt: UUID) async throws -> PlanResetOutcome {
        guard let session else {
            if accountBlocked || accountClosing != nil { throw CodexAppServer.Failure.notRunning }
            throw ResetNeedsMessage()
        }
        return try await session.useReset(credit: credit, attempt: attempt)
    }

    private func replay(_ turns: [JSONValue], _ session: CodexSession) async -> CodexTranslator.Replayed {
        let wanted = turns.map { CodexRolloutReader.Turn(id: $0["id"]?.string ?? "", start: CodexTranslator.date($0["startedAt"])) }
        let reader = rollout
        let (settings, read) = await Task.detached(priority: .userInitiated) { () -> (CodexRollout, CodexRolloutReader?) in
            var reader = reader
            let settings = reader?.read(wanted) ?? CodexRollout()
            return (settings, reader)
        }.value
        rollout = read
        let agents = await session.agentThreads(CodexTranslator.agents(in: turns))
        translator.agentThreads.merge(agents) { live, _ in live }
        return await CodexTranslator.replayed(turns, rollout: settings, folder: options.folder, agents: agents)
    }

    package func listModels() async -> [ModelOption]? {
        guard let session, let list = try? await session.models() else { return nil }
        return options(list)
    }

    private func options(_ list: [JSONValue]) -> [ModelOption] {
        list.compactMap { json -> ModelOption? in
            guard let id = json["id"]?.string, json["hidden"]?.bool != true else { return nil }
            let efforts = json["supportedReasoningEfforts"]?.array?.compactMap { $0["reasoningEffort"]?.string ?? $0.string }
            let tier = CodexSession.fastTier(json)
            fastTiers[id] = tier
            return ModelOption(
                id: id, name: json["displayName"]?.string ?? id, resolved: json["model"]?.string ?? id,
                efforts: efforts ?? [], supportsFastMode: tier != nil)
        }
    }

    nonisolated static let builtinCommands = [
        SlashCommand(name: "plan", description: "Plan mode", hint: "", kind: .command),
        SlashCommand(name: "compact", description: "Summarize the thread to free up context", hint: "", kind: .command),
        SlashCommand(name: "goal", description: "Set a goal Codex keeps working toward until it is done", hint: "[objective|clear]", kind: .command),
        SlashCommand(name: "review", description: "Review the uncommitted changes", hint: "[instructions]", kind: .command),
        SlashCommand(name: "init", description: "Create an AGENTS.md file with instructions for Codex", hint: "", kind: .command),
        .rename,
    ]

    package enum Typed: Equatable {
        case plan, compact
        case rename(String)
        case goal(String), goalShow, goalClear
        case review(JSONValue)
        case prompt(String)
    }

    package nonisolated static func typed(_ text: String) -> Typed? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let name = String(trimmed.dropFirst().prefix { !$0.isWhitespace })
        let rest = trimmed.dropFirst(1 + name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "plan" where rest.isEmpty: return .plan
        case "compact" where rest.isEmpty: return .compact
        case "rename": return .rename(rest)
        case "goal": return rest.isEmpty ? .goalShow : rest == "clear" ? .goalClear : .goal(rest)
        case "review": return .review(rest.isEmpty ? ["type": "uncommittedChanges"] : ["type": "custom", "instructions": .string(rest)])
        case "init" where rest.isEmpty: return .prompt(initPrompt)
        default: return nil
        }
    }

    nonisolated static func goalLine(_ goal: JSONValue?) -> String {
        guard let objective = goal?["objective"]?.string else { return "No goal set. Usage: /goal <objective>, or /goal clear" }
        let status = goal?["status"]?.string.map { " (\($0))" } ?? ""
        return "Goal: \(objective)\(status)"
    }

    nonisolated static let initPrompt = """
        Generate a file named AGENTS.md that serves as a contributor guide for this repository.
        Before writing, check whether AGENTS.md already exists in the current working directory. If it does, do not overwrite or modify it.
        Your goal is to produce a clear, concise, and well-structured document with descriptive headings and actionable explanations for each section.
        Follow the outline below, but adapt as needed — add sections if relevant, and omit those that do not apply to this project.

        Document Requirements

        - Title the document "Repository Guidelines".
        - Use Markdown headings (#, ##, etc.) for structure.
        - Keep the document concise. 200-400 words is optimal.
        - Keep explanations short, direct, and specific to this repository.
        - Provide examples where helpful (commands, directory paths, naming patterns).
        - Maintain a professional, instructional tone.

        Recommended Sections

        Project Structure & Module Organization

        - Outline the project structure, including where the source code, tests, and assets are located.

        Build, Test, and Development Commands

        - List key commands for building, testing, and running locally (e.g., npm test, make build).
        - Briefly explain what each command does.

        Coding Style & Naming Conventions

        - Specify indentation rules, language-specific style preferences, and naming patterns.
        - Include any formatting or linting tools used.

        Testing Guidelines

        - Identify testing frameworks and coverage requirements.
        - State test naming conventions and how to run tests.

        Commit & Pull Request Guidelines

        - Summarize commit message conventions found in the project’s Git history.
        - Outline pull request requirements (descriptions, linked issues, screenshots, etc.).

        (Optional) Add other sections if relevant, such as Security & Configuration Tips, Architecture Overview, or Agent-Specific Instructions.
        """

    private func controls(_ session: CodexSession) async -> ChatControls {
        let list = (try? await session.models()) ?? []
        let models = options(list)
        var current = await session.model
        titleModel = models.first { $0.id.contains("luna") || $0.id.contains("mini") || $0.id.contains("nano") }?.id
        if current == nil || !models.contains(where: { $0.id == current }) {
            let fallback = (list.first { $0["isDefault"]?.bool == true } ?? list.first)?["id"]?.string
            if let fallback {
                if let old = current { yield(.notice("\(old) isn't available on this account, using \(fallback)")) }
                await session.setModel(fallback)
                current = fallback
            }
        }
        let skills = (try? await session.skills()) ?? []
        let commands =
            Self.builtinCommands
            + skills.compactMap { json -> SlashCommand? in
                guard let name = json["name"]?.string, json["enabled"]?.bool != false else { return nil }
                return SlashCommand(
                    name: name, description: json["shortDescription"]?.string ?? json["description"]?.string ?? "",
                    hint: "", kind: .skill)
            }
        let running = await session.reasoningEffort
        let effort = options.effort ?? running
            ?? current.flatMap { id in list.first { $0["id"]?.string == id } }?["defaultReasoningEffort"]?.string
        return ChatControls(models: models, model: current, effort: effort, commands: commands)
    }

    private func settleUnfinished() {
        for thread in translator.unfinishedAgents() {
            guard let info = translator.agentThreads[thread], info.path != nil else { continue }
            switch info.outcome() {
            case .finished: translator.agentEnded(thread, .completed, info, source: .fileFinished, via: "replay")
            case .running:
                yield(.agentResumed(id: thread))
                translator.log.resumed("codex", chat: sessionId, agent: thread, via: "replay, rollout still written")
                follow(thread, info)
            case .stopped:
                translator.log.status(
                    "codex", chat: sessionId, agent: thread, to: "stopped", source: Self.source(of: info), via: "replay")
            }
        }
        flush()
    }

    private static func source(of info: CodexAgentThread) -> AgentLog.Source {
        switch info.lastEnd {
        case .completed?: .fileFinished
        case .aborted?: .fileStopMarker
        case nil: .fileStaleness
        }
    }

    private func follow(_ thread: String, _ first: CodexAgentThread) {
        guard follows[thread] == nil, let path = first.path else { return }
        observed.insert(thread)
        follows[thread] = Task {
            var info = first
            while !Task.isCancelled, !translator.isFinished(thread) {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value ?? 0
                if size != info.size {
                    let known = info
                    info = await Task.detached {
                        var fresh = CodexAgentThread(nickname: known.nickname, role: known.role)
                        fresh.readOutcome(rollout: path)
                        return fresh
                    }.value
                }
                guard !Task.isCancelled else { break }
                switch info.outcome() {
                case .running: continue
                case .finished: translator.agentEnded(thread, .completed, info, source: .fileFinished)
                case .stopped: translator.agentEnded(thread, .stopped, info, source: Self.source(of: info))
                }
                flush()
            }
            follows[thread] = nil
        }
    }

    private let stops = CodexAutoStops()

    private func reviewed(_ event: CodexEvent) {
        switch event {
        case .raw("item/autoApprovalReview/completed", let params):
            guard let card = stops.reviewed(params) else { return }
            var approval = Approval(id: card.id, title: card.title, detail: card.refusal, body: nil, canAlwaysAllow: false, questions: [])
            approval.autoStop = true
            approval.allowNote = card.refusal
            approval.retryMessage = card.refusal == nil ? CodexAutoStops.retry(card.command) : nil
            approval.tool = "commandExecution"
            approval.command = card.command
            approval.cwd = params["action"]?["cwd"]?.string ?? options.folder.path
            yield(.approvalRequested(approval))
        case .exited:
            for id in stops.exited() { yield(.approvalWithdrawn(id)) }
        default: break
        }
    }

    private func quietRead() async {
        guard let session, let snapshot = await session.rateLimitsSnapshot(account: planAccount) else { return }
        PlanSnapshotLog.shared.append(snapshot)
        options.planWindows?(snapshot)
    }

    private func handle(_ event: CodexEvent) {
        reviewed(event)
        if case .raw("account/rateLimits/updated", let params) = event {
            let snapshot = PlanSnapshot.codex(rateLimits: params, account: planAccount, source: "stream")
            PlanSnapshotLog.shared.append(snapshot)
            options.planWindows?(snapshot)
            PlanQuietReads.shared.busy("codex", account: planAccount)
        }
        translator.translate(event)
        flush()
        if case .raw("thread/settings/updated", let params) = event, let settings = params["threadSettings"] {
            reportFast(settings["serviceTier"]?.string)
        }
        if case .turnCompleted(let result) = event {
            KoreUsageRefresh.soon("codex")
            PlanQuietReads.shared.ended("codex", account: planAccount) { [weak self] in await self?.quietRead() }
            if result.status == "completed" { unwritten = false }
            saveTitle()
        }
        if case .stderr(let text) = event { stderrTail.append(text) }
        if case .error(let message, false) = event { stderrTail.append("error: \(message)\n") }
        if case .remoteControl(let status, let serverName, _) = event { remoteStatus(status, serverName: serverName) }
        if case .exited(let status) = event {
            remoteUp = false
            if remoteWanted { yield(.remoteControl(RemoteControl(state: .failed(ClaudeBackend.remotePaused), place: remotePlace))) }
            if let ended = session { logExit(ended, reported: status) }
            resumeId = sessionId
            session = nil
            pump = nil
            translator.cliExited(observed: observedAgents)
            flush()
        }
    }

    private var stderrTail = StderrTail()

    private func logExit(_ session: CodexSession, reported: Int32? = nil) {
        let chat = sessionId
        let log = log
        let stderr = stderrTail.take()
        Task.detached(priority: .utility) {
            var process = await session.process
            for _ in 0..<40 where process.end == nil {
                try? await Task.sleep(for: .milliseconds(200))
                process = await session.process
            }
            log.exited("codex", chat: chat, pid: process.id, end: process.end, reported: reported ?? -1, asked: process.closeAsked, stderr: stderr)
        }
    }

    private func flush() {
        let (events, changes) = translator.take()
        for event in events {
            if case .titleChanged = event { mayTitle = false }
            if case .titleAnnounced = event { mayTitle = false }
            if case .agentResumed(let id) = event {
                observed.remove(id)
                follows.removeValue(forKey: id)?.cancel()
            }
            switch event {
            case .commandStarted, .commandChanged, .commandEnded: terminalPollStep = 0
            default: break
            }
            yield(event)
        }
        pollTerminals()
        let folder = options.folder
        for (turn, task) in changes {
            Task {
                let changes = await task.value
                if !changes.isEmpty { yield(.turnChanges(turn, changes)) }
                if !changes.isEmpty {
                    Task.detached(priority: .utility) { TurnChangeLog.record(changes, key: turn, folder: folder) }
                }
            }
        }
    }

    private func yield(_ event: ChatEvent) {
        if case .agentSpawned(let agent) = event, let parent = agent.parent.sub, observed.contains(parent) {
            observed.insert(agent.id)
        }
        EventLog.write(event)
        sink.yield(event)
        EventLog.loadAgents(event, from: self)
        if case .agentSpawned(let agent) = event, agent.kind == nil { readKind(agent.id) }
    }

    private func readKind(_ id: String) {
        guard let session else { return }
        Task { [weak self] in
            guard let forked = await session.agentForked(id) else { return }
            self?.yield(.agentKind(id: id, forked ? .fork : .fresh))
        }
    }

    private var sentTurns: [String: String] = [:]

    private var turnNote: String?

    package func noteNextTurn(_ note: String) { turnNote = note }

    package func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        var text = text
        let typed = files.isEmpty ? Self.typed(text) : nil
        if typed == .plan {
            await setPlanMode(!options.planMode)
            return false
        }
        try await start()
        guard let session else { return false }
        switch typed {
        case .compact:
            try await compactNow(session)
            return true
        case .rename(let name):
            guard !name.isEmpty else {
                yield(.notice(SlashCommand.renameUsage))
                return false
            }
            try await rename(name)
            yield(.titleChanged(name, rename: true))
            yield(.notice("Renamed to \(name)"))
            return false
        case .goal(let objective):
            try await session.setGoal(objective)
            yield(.notice("Goal set"))
            return false
        case .goalShow:
            yield(.notice(Self.goalLine(try await session.goal())))
            return false
        case .goalClear:
            yield(.notice(try await session.clearGoal() ? "Goal cleared" : "No goal to clear"))
            return false
        case .review(let target):
            try await session.review(target)
            return true
        case .prompt(let prompt):
            text = prompt
        case .plan, nil:
            break
        }
        if mayTitle, titlePrompt == nil, !KoreReportWords.isKore(text) {
            titlePrompt = FallbackTitle.from(text)
            titlePromptText = text
        }
        if let note = turnNote {
            turnNote = nil
            try? await session.inject([["type": "message", "role": "developer", "content": [["type": "input_text", "text": .string(note)]]]])
        }
        let input: JSONValue =
            files.isEmpty
            ? [["type": "text", "text": .string(text), "text_elements": []]]
            : await Task.detached { Attachments.codexInput(text: text, files: files, media: await AttachedMedia.read(files)) }.value
        if let queued {
            if await session.activeTurnId != nil {
                translator.queuedRequest(queued)
                log.queue("send", "codex", chat: sessionId, id: queued, via: "steer")
                do {
                    let turn = try await session.steer(input: input, clientId: queued)
                    translator.queuedAccepted(queued, turn: turn)
                    flush()
                    return true
                } catch {
                }
            }
            log.queue("send", "codex", chat: sessionId, id: queued, via: "start")
            // A turn can start between this check and turn/start; Codex then steers it without another turn/started.
            translator.queuedRequest(queued, startsTurn: true)
        }
        let began = translator.files.begin()
        await translator.files.ready()
        translator.ownTurnSent = true
        do {
            let turn = try await session.send(input: input, clientId: queued)
            if let queued { translator.queuedAccepted(queued, turn: turn) }
            if let id, let turn { sentTurns[id] = turn }
            flush()
        } catch {
            translator.ownTurnSent = false
            if let queued {
                translator.queuedRejected(queued)
                log.queue("rejected", "codex", chat: sessionId, id: queued, via: "start")
            }
            if began { translator.files.discard() }
            throw error
        }
        return true
    }

    package func interrupt() async {
        try? await session?.interrupt()
    }

    package func respond(to approvalID: String, _ decision: Decision) async {
        if approvalID.hasPrefix(CodexAutoStops.idPrefix) {
            guard let card = stops.take(approvalID), card.refusal == nil, case .allow = decision, let session else { return }
            do { try await session.approveDenied(card.event) } catch { yield(.notice("Couldn't let it run once: \(Chat.reason(error))")) }
            return
        }
        guard let request = translator.request(approvalID), let session else { return }
        try? await session.respond(to: request, Self.decision(decision, for: request))
    }

    package static func decision(_ decision: Decision, for request: CodexApproval) -> CodexDecision {
        switch decision {
        case .allow, .approvePlan: .accept
        case .allowAlways: request.kind == .command ? request.proposedAmendment.map { .acceptWithAmendment($0) } ?? .acceptForSession : .acceptForSession
        case .deny, .keepPlanning: .decline
        case .answers(let answers): .answers(answers)
        }
    }

    package func compact(instructions: String) async throws {
        try await start()
        guard let session else { return }
        try await compactNow(session)
        if !instructions.isEmpty { yield(.notice("Codex compacts without instructions, so yours weren't used")) }
    }

    private func compactNow(_ session: CodexSession) async throws {
        translator.compactRequested = true
        do {
            try await session.compact()
        } catch {
            translator.compactRefused()
            throw error
        }
    }

    package func setModeCeiling(_ level: Int?) { options.modeCeiling = level }
    package func setModeMost(_ id: String?) { options.modeMost = id }

    package func setMode(_ id: String) async throws {
        options.mode = id
        translator.userChanged(mode: id)
        flush()
        if let permissions = CodexSession.Permissions(rawValue: id) { await session?.setPermissions(permissions) }
    }

    package func setPlanMode(_ on: Bool) async {
        options.planMode = on
        translator.userChanged(plan: on)
        flush()
        await session?.setPlanMode(on)
    }

    package func setModel(_ id: String) async throws {
        if let session, isFast(await session.serviceTier) || options.fastMode == true {
            try await session.setServiceTier(fastTier(id))
            options.fastMode = true
            reportFast(await session.serviceTier)
        } else if session == nil, options.fastMode == nil, fastReported == true {
            options.fastMode = true
        }
        options.model = id
        await session?.setModel(id)
        if let window = await Task.detached(operation: { CodexModelWindow.window(for: id) }).value {
            translator.userChanged(window: window)
            flush()
        }
    }

    package func setEffort(_ level: String) async {
        options.effort = level
        await session?.setEffort(level)
    }

    package func setFastMode(_ on: Bool) async throws {
        guard let session else { throw CodexAppServer.Failure.notRunning }
        let running = await session.model
        let model = options.model ?? running
        let tier = on ? fastTier(model) : nil
        guard !on || tier != nil else {
            throw CodexAppServer.Failure.rpc(code: -32600, message: "Fast mode is unavailable for this model")
        }
        try await session.setServiceTier(tier)
        options.fastMode = on
        reportFast(await session.serviceTier)
    }

    package func rename(_ title: String) async throws {
        mayTitle = false
        customName = title
        try await start()
        try await session?.rename(title)
    }

    // A just-started Codex thread can report its rollout empty; retry once.
    private func saveTitle() {
        guard mayTitle, let name = titlePrompt, let session else { return }
        mayTitle = false
        let prompt = titlePromptText ?? name
        let model = titleModel ?? options.model
        Task {
            do {
                try await session.rename(name)
            } catch {
                try? await Task.sleep(for: .milliseconds(500))
                do { try await session.rename(name) } catch {
                    #if canImport(os)
                    Self.log.warning("Couldn't save the thread's name: \(error.localizedDescription, privacy: .public)")
                    #endif
                }
            }
            guard let model, let title = await session.generateTitle(from: prompt, model: model), customName == nil else { return }
            try? await session.rename(title)
            yield(.titleChanged(title))
        }
    }

    private func pollTerminals(restart: Bool = false) {
        if restart {
            terminalPollStep = 0
            terminalPoll?.cancel()
            terminalPoll = nil
        }
        guard terminalPoll == nil, translator.commands.hasLive, session != nil else { return }
        terminalPollRun += 1
        let run = terminalPollRun
        terminalPoll = Task {
            while !Task.isCancelled, translator.commands.hasLive, let session {
                for owner in translator.commands.liveOwners {
                    guard let terminals = try? await session.backgroundTerminals(of: owner.sub) else { continue }
                    translator.terminalsListed(terminals, owner: owner)
                }
                terminalPollStep = translator.hasPending ? 0 : terminalPollStep + 1
                flush()
                let wait = watching ? 2 : Self.pollBackoff[min(terminalPollStep, Self.pollBackoff.count - 1)]
                try? await Task.sleep(for: .seconds(wait))
            }
            if terminalPollRun == run { terminalPoll = nil }
        }
    }

    package func stopCommand(_ id: String) async throws {
        guard let session else { throw CodexAppServer.Failure.notRunning }
        guard let terminal = translator.commands.terminal(id) else { return }
        translator.stopRequested(id)
        let terminated: Bool
        do {
            terminated = try await session.terminate(process: terminal.process, in: terminal.owner.sub)
        } catch {
            translator.stopRefused(id)
            throw error
        }
        if !terminated {
            translator.stopRefused(id)
            translator.commandGone(id)
            flush()
        }
    }

    package func watchCommands(_ closely: Bool) async {
        let opened = closely && !watching
        watching = closely
        pollTerminals(restart: opened)
    }

    package func stopAgent(_ id: String) async {
        guard let turn = translator.childTurn(id) else { return }
        try? await session?.interrupt(thread: id, turn: turn)
    }

    package func agentHistory(_ id: String) async -> [ChatEvent] {
        try? await start()
        guard let session, let turns = try? await session.readThread(id) else { return [] }
        let history = await CodexTranslator.agentHistory(turns, agent: id, folder: options.folder, agents: translator.agentThreads)
        translator.adopt(history.carried, history: true)
        return history.events
    }

    // Fork in the new tab's app-server: a thread forked here would stay this process's to write.
    package func fork(message id: String?, text: String) async throws -> ForkStart {
        try await start()
        guard let session, let thread = sessionId else { return .fresh }
        let found = try await locate(session, thread, id: id, text: text)
        return found.before.map { .pending(ForkPoint(from: thread, at: $0)) } ?? .fresh
    }

    private struct Located {
        let turn: String
        let later: [String]
        var before: String?
    }

    private func locate(_ session: CodexSession, _ thread: String, id: String?, text: String) async throws -> Located {
        if let id = id.map({ sentTurns[$0] ?? $0 }),
            let found = try await scan(session, thread, view: .notLoaded, unique: false, at: { $0["id"]?.string == id })
        {
            return found
        }
        guard !text.isEmpty, let found = try await scan(session, thread, view: .summary, unique: true, at: Self.sent(text)) else {
            throw ForkError.notFound
        }
        return found
    }

    private func scan(
        _ session: CodexSession, _ thread: String, view: CodexSession.TurnsView, unique: Bool, at match: (JSONValue) -> Bool
    ) async throws -> Located? {
        var cursor: String?
        var newer: [String] = []
        var found: Located?
        repeat {
            let page = try await session.turns(of: thread, before: cursor, limit: 50, view: view)
            for turn in page.turns.reversed() {
                let id = turn["id"]?.string ?? ""
                if found != nil, found?.before == nil {
                    found?.before = id
                    if !unique { return found }
                }
                if match(turn) {
                    guard found == nil else { throw ForkError.ambiguous }
                    found = Located(turn: id, later: newer)
                }
                newer.append(id)
            }
            cursor = page.earlier
        } while cursor != nil
        return found
    }

    // The previous app-server can hold the thread for a moment; a refusal for that reason isn't final.
    private func open(_ session: CodexSession, page: Int?) async throws -> (turns: [JSONValue], earlier: String?)? {
        for _ in 0..<10 {
            do {
                return try await session.open(page: page)
            } catch CodexAppServer.Failure.rpc(_, let message) where message.contains("active writer") {
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        return try await session.open(page: page)
    }

    private static func sent(_ text: String) -> (JSONValue) -> Bool {
        { turn in
            (turn["items"]?.array ?? []).contains { item in
                item["type"]?.string == "userMessage"
                    && (item["content"]?.array ?? []).compactMap { $0["text"]?.string }.filter { !Attachments.isFileNote($0) }
                        .joined(separator: "\n") == text
            }
        }
    }

    package func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        try await rollbacks.run { [self] in try await revert(message: id, text: text) }
    }

    private let rollbacks = OneAtATime()

    package func restorePlan() async -> FileRestorePlan? { await TurnFiles.plan(session: sessionId, folder: options.folder) }
    package func restoreFiles() async -> FileRestorePlan? { await TurnFiles.restore(session: sessionId, folder: options.folder) }

    private func revert(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        try await start()
        guard let session, let thread = sessionId else { throw ForkError.notSaved }
        let found = try await locate(session, thread, id: id, text: text)
        let work = translator.work(of: Set(found.later + [found.turn]))
        for terminal in work.terminals { _ = try? await session.terminate(process: terminal.process, in: terminal.owner.sub) }
        for child in work.children { try? await session.interrupt(thread: child.thread, turn: child.turn) }
        try await session.revert(thread, before: found.turn)
        FileHistory.of(thread).cut(key: found.turn)
        let page = try await session.turns(of: thread, limit: Self.pageTurns)
        earlierFrom = page.earlier
        rollout = await session.rolloutPath.map(CodexRolloutReader.init)
        let replayed = await replay(page.turns, session)
        translator.adopt(replayed.carried)
        return (replayed.events, page.earlier != nil)
    }

    package func forkAtEnd() async throws -> ForkStart {
        try await start()
        guard let session, let thread = sessionId else { return .fresh }
        let newest = try await session.turns(of: thread, before: nil, limit: 1, view: .notLoaded)
        guard let last = newest.turns.last?["id"]?.string else { return .fresh }
        return .pending(ForkPoint(from: thread, at: last))
    }

    package func earlier() async -> (events: [ChatEvent], more: Bool)? { await earlier(turns: Self.pageTurns) }

    package func earlierMessages() async -> [EarlierMessage] {
        guard let cursor = earlierFrom else { return [] }
        return await earlierMessages(before: cursor)
    }

    package func unloadPoint(message id: String?, text: String) async -> UnloadPoint? {
        guard let session, let thread = sessionId, let found = try? await locate(session, thread, id: id, text: text),
            let newest = try? await session.turns(of: thread, before: nil, limit: found.later.count + 1, view: .notLoaded),
            newest.turns.first?["id"]?.string == found.turn, let earlier = newest.earlier
        else { return nil }
        return UnloadPoint(earlier: earlier, messages: await earlierMessages(before: earlier))
    }

    package func unloaded(to earlier: String) { earlierFrom = earlier }

    private func earlierMessages(before from: String) async -> [EarlierMessage] {
        guard let session, let thread = sessionId else { return [] }
        var cursor = from
        var turns: [JSONValue] = []
        while let older = try? await session.turns(of: thread, before: cursor, limit: 200, view: .summary) {
            turns = older.turns + turns
            guard let next = older.earlier else { break }
            cursor = next
        }
        return turns.enumerated().compactMap { index, turn in
            let first = (turn["items"]?.array ?? []).map(CodexItem.init).first { $0.type == "userMessage" }
            return first.map { EarlierMessage(text: CodexTranslator.prompt($0.raw["content"] ?? []).0, turns: turns.count - index) }
        }
    }

    package func history(before cursor: String?, turns: Int) async -> HistoryPage? {
        guard let from = cursor ?? earlierFrom else { return nil }
        if session == nil { try? await start() }
        guard let session, let thread = sessionId, let older = try? await session.turns(of: thread, before: from, limit: turns) else { return nil }
        let replayed = await replay(older.turns, session)
        return HistoryPage(events: replayed.events, earlier: older.earlier)
    }

    package func earlier(turns: Int) async -> (events: [ChatEvent], more: Bool)? {
        guard let from = earlierFrom else { return nil }
        try? await start()
        guard let session, let thread = sessionId,
            let older = try? await session.turns(of: thread, before: from, limit: turns)
        else { return nil }
        earlierFrom = older.earlier
        let replayed = await replay(older.turns, session)
        translator.adopt(replayed.carried, history: true)
        return (replayed.events, older.earlier != nil)
    }

    package var observedAgents: Set<String> { observed }

    package func relaunchAfterAccountChange() async -> Bool {
        if let accountClosing { return await accountClosing.value }
        let task = Task { await stopForAccountChange() }
        accountClosing = task
        let result = await task.value
        accountClosing = nil
        return result
    }

    private func stopForAccountChange() async -> Bool {
        let startup = starting
        let opening = opening
        startup?.cancel()
        opening?.cancel()
        terminalPoll?.cancel()
        terminalPoll = nil
        pump?.cancel()
        pump = nil
        let initializing: CodexSession?
        do { initializing = try await opening?.value }
        catch { initializing = nil; if let pending = error as? PendingCLIShutdown { pendingShutdown = pending } }
        if let pendingShutdown {
            guard await pendingShutdown.wait(within: .seconds(6)) else {
                accountBlocked = true
                yield(.notice("The previous account is still stopping. Try switching again.", isError: true))
                return false
            }
            self.pendingShutdown = nil
        }
        let old = session ?? initializing
        if let old, !(await old.close(waiting: .seconds(6))) {
            accountBlocked = true
            yield(.notice("The previous account is still stopping. Try switching again.", isError: true))
            return false
        }
        _ = try? await startup?.value
        if let old { log.relaunch("codex", chat: sessionId, reason: "account changed"); logExit(old) }
        resumeId = sessionId
        session = nil
        self.opening = nil
        refused = nil
        translator.accountStopped(observed: observedAgents)
        flush()
        accountBlocked = false
        return true
    }

    package func relaunch(reason: String) async {
        refused = nil
        await end(reason: reason)
        if remoteWanted { Task { try? await start() } }
    }

    package func rest() async -> Bool {
        guard session != nil, starting == nil, !remoteWanted else { return false }
        await end(reason: "idle")
        return true
    }

    private func end(reason: String) async {
        guard let session else { return }
        log.relaunch("codex", chat: sessionId, reason: reason)
        translator.relaunched()
        translator.cliExited(observed: observedAgents)
        flush()
        terminalPoll?.cancel()
        terminalPoll = nil
        pump?.cancel()
        pump = nil
        resumeId = sessionId
        self.session = nil
        await session.close()
        logExit(session)
    }

    package func close() async {
        terminalPoll?.cancel()
        terminalPoll = nil
        for follow in follows.values { follow.cancel() }
        follows = [:]
        pump?.cancel()
        pump = nil
        let session = session
        self.session = nil
        await session?.close()
        if let session { logExit(session) }
        sink.finish()
    }
}
