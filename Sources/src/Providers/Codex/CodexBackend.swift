import Foundation
import KoreCore
#if canImport(os)
import os
#endif

/// A Codex chat: one `codex app-server` process (JSON-RPC), one thread.
@MainActor
package final class CodexBackend: ChatBackend {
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
    /// Ownership outlives a watcher: an external agent can finish while its command still runs.
    private var observed: Set<String> = []
    private var pump: Task<Void, Never>?
    private var replayPending: Bool
    private var resumeId: String?
    /// A fork not opened yet: its first launch forks `resumeId` through this turn.
    private var forkAt: String?
    /// A thread Kore starts has no name until a client sets one. After its first turn Kore saves
    /// the first prompt's `FallbackTitle` as its name (what the Codex extension saves when it
    /// can't generate a title), unless a name came from anywhere first: Kore never replaces one.
    private var mayTitle: Bool
    private var titlePrompt: String?
    /// The first message, whole, for the title.
    private var titlePromptText: String?
    /// The model that writes the chat's title: the account's smallest offered, else the chat's.
    private var titleModel: String?
    /// Where the turns before the ones shown start (`thread/turns/list`'s cursor), and the
    /// rollout, read back as far as they need.
    private var earlierFrom: String?
    private var rollout: CodexRolloutReader?
    /// Child threads another client runs, followed through their rollouts.
    private var follows: [String: Task<Void, Never>] = [:]
    /// Turns per page: the newest when a chat opens, then each `earlier()`.
    private static let pageTurns = 10
    /// How many times the app-server was started (a relaunch, or a send after it exited, starts it again).
    private var launches = 0
    /// The signed-in login's key in the plan snapshot log, once its app-server said it.
    private var planAccount: String?
    /// The thread was started here and hasn't completed a turn: Codex writes a thread's rollout
    /// with its first turn, so until then there's nothing to resume, and a launch again starts a
    /// fresh thread with the chat's settings (unless a failed turn left a rollout after all).
    private var unwritten = false
    private var rolloutPath: String?
    /// Codex refused to resume the thread (its answer, not a crash): a launch again would be
    /// refused the same way, so sends say so without starting the app-server, until the
    /// account changes (`relaunch`).
    private var refused: (any Error)?
    /// The user's name for the chat (`rename`): a fresh thread in place of an unwritten one takes it too.
    private var customName: String?
    private let log = SessionLog.shared
    #if canImport(os)
    private static let log = Logger(subsystem: "Kore", category: "codex")
    #endif
    /// Reads the threads' background terminals while any outlived its turn (`pollTerminals`).
    private var terminalPoll: Task<Void, Never>?
    /// Lists in a row that changed nothing: the next waits longer (`pollBackoff`).
    private var terminalPollStep = 0
    private var terminalPollRun = 0
    /// Seconds between lists while nothing changes. A terminal's end comes as its item's event
    /// anyway: a list only catches what no event said (a process's id, one that ended unheard).
    package static let pollBackoff: [Int] = [10, 30, 60, 120]
    /// A pane listing commands is open: they're read more often.
    private var watching = false
    /// Each model's fast service tier (`model/list`), for those that have one.
    private var fastTiers: [String: String] = [:]
    /// Fast mode as last reported to the chat.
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
        // A relaunch may be on another login (a switch): unknown until it says.
        planAccount = nil
        // A thread with no rollout can't be resumed: a fresh one takes its place.
        let fresh = unwritten && forkAt == nil && !CodexSession.rolloutExists(rolloutPath)
        let resume = fresh ? nil : sessionId
        let kind = fresh ? "fresh" : launches > 1 ? "again" : forkAt != nil ? "fork" : sessionId != nil ? "resume" : "new"
        // An imported chat's other-agent instructions (a CLAUDE.md), given each time it opens.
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
            // A restricted folder's own Codex config stays off (`FolderTrust`).
            launch.untrusted = options.restricted?() ?? false
            // Its auto-compact limit at the wheel's window, the model's effective one, when known.
            if let model = options.model { launch.compactWindow = await Task.detached { CodexModelWindow.window(for: model) }.value }
            if options.agentPass != nil {
                // Kore's own tools for the agent (`KoreReach`).
                let server = options.agentServer ?? KoreReach.mac
                launch.serverArguments = KoreReach.codexArguments(server)
                launch.pathFirst = server.pathFolder
                launch.developerInstructions = KoreReach.instructions(with: instructions, server)
            }
            // Not on a thread the last Kore's app-server may still be on.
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
        // The login this thread runs on, for usage attribution: read from the app-server's own
        // login (no plan request), beside the launch rather than before it.
        let launched = launches
        Task { [weak self, folder = options.folder] in
            let account = PlanSnapshot.account(email: await session.accountEmail())
            guard let self, self.launches == launched, let account else { return }
            self.planAccount = account
            KoreSessions.shared.record(cli: "codex", session: noted, folder: folder, launch: kind, account: account)
        }
        let began = ContinuousClock.now
        if replayPending { log.replayStart("codex", chat: sessionId, read: "thread") }
        // A resumed or forked thread's newest turns, read while Codex resumes it.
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
        // Codex had no rollout to resume after all (`CodexSession.isMissingRollout`).
        let replaced = await session.startedFresh
        if replaced { log.relaunch("codex", chat: resume, reason: "no rollout to resume, new thread") }
        if resume == nil && forkAt == nil || replaced { unwritten = true }
        if fresh || replaced, let customName {
            // The new thread takes the chat's name after its first turn, as a new chat does.
            mayTitle = true
            titlePrompt = customName
        }
        if forkAt != nil {
            // The fork is its own thread from here on (a relaunch resumes it).
            forkAt = nil
            resumeId = await session.threadId
            if let title = options.forkTitle { try? await session.rename(title) }
        }
        if replayPending {
            replayPending = false
            earlierFrom = newest?.earlier
            rollout = await session.rolloutPath.map(CodexRolloutReader.init)
            var replayed = await replay(newest?.turns ?? [], session)
            // Under the chat's ceiling (`ModeCeilings`), and the replay's last word says so.
            var held: [ChatEvent] = []
            // Above it: the mode it launched in, which is under it (`launch()`).
            if let ended = replayed.carried.mode, ProviderDescriptor.codex.held(ended, under: options.modeCeiling, most: options.modeMost) != ended, case let mode = options.mode {
                replayed.carried.mode = mode
                held = [.modeChanged(ModeChange(mode: mode, previous: ended, source: .session, at: .now))]
            }
            translator.adopt(replayed.carried)
            // It carries on with the settings its history ended with (the pill shows them), not
            // the ones it launched with.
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
                // A new sub-agent's nickname, before the event that makes its card.
                let unseen = self.translator.unseenAgents(in: event)
                if !unseen.isEmpty { self.translator.agentThreads.merge(await session.agentThreads(unseen)) { _, new in new } }
                self.handle(event)
            }
        }
        let controls = await controls(session)
        fastReported = nil
        yield(.controlsLoaded(controls))
        await settleFastMode(session, model: controls.model)
        // Remote control stays on across a launch again.
        remoteUp = false
        if remoteWanted { linkRemote(session) }
    }

    private func fastTier(_ model: String?) -> String? { model.flatMap { fastTiers[$0] } }

    /// The thread on the user's choice, when they made one in this chat (a launch again, a
    /// fork), and the chat told what it runs on.
    private func settleFastMode(_ session: CodexSession, model: String?) async {
        var tier = await session.serviceTier
        if options.fastMode != nil || isFast(tier) {
            let wanted = options.fastMode ?? true
            let want = wanted ? fastTier(model) : nil
            // A resumed/forked chat may choose a model without a fast tier.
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

    // MARK: - Remote control

    /// Remote control is on for this chat: made again by each launch.
    private var remoteWanted = false
    /// This app-server's link has come up: a "disabled" after it means it was turned off elsewhere
    /// (before it, it's the app-server's state from before Kore asked).
    private var remoteUp = false
    /// The name the codex CLI's remote clients see this Mac by.
    private var remotePlace: String?
    /// A short code pairing a new remote client, while it's valid.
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
        // The old login's link ends with its app-server anyway; this ends it at once.
        if let session { Task { _ = try? await session.setRemoteControl(false) } }
    }

    /// Makes the link again after a launch; a refusal ends it, with the CLI's reason.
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

    /// `remoteControl/status/changed`, or an answer carrying the same.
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
            // Turned off elsewhere (the CLI's own command), once it was up.
            if remoteUp { remoteOff() }
        default:
            yield(.remoteControl(RemoteControl(state: .connecting, place: remotePlace)))
        }
    }

    /// A short code for pairing a new remote client, shown on the mark until it expires.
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

    /// Through the chat's app-server; once it has exited, or before it starts, a short-lived one.
    package func usage() async throws -> PlanReading {
        if let session, let reading = try? await session.planUsage() { return reading }
        return try await PlanUsage.codex()
    }

    package func koreShares(for reading: PlanReading) async -> KoreShares? {
        await Task.detached(priority: .utility) { await KoreUsage.shared.shares(for: reading, cli: "codex") }.value
    }

    /// A confirmed reset stays on this server's account. If it dies during an account switch,
    /// fail and let the user retry after a fresh reading; a new server could use another login.
    /// A resting chat starts none for it: the user sends a message first.
    package func useReset(credit: String?, attempt: UUID) async throws -> PlanResetOutcome {
        guard let session else {
            if accountBlocked || accountClosing != nil { throw CodexAppServer.Failure.notRunning }
            throw ResetNeedsMessage()
        }
        return try await session.useReset(credit: credit, attempt: attempt)
    }

    /// A page of turns as events, with their settings from the rollout, parsed off the main
    /// thread on a translator of its own.
    private func replay(_ turns: [JSONValue], _ session: CodexSession) async -> CodexTranslator.Replayed {
        let wanted = turns.map { CodexRolloutReader.Turn(id: $0["id"]?.string ?? "", start: CodexTranslator.date($0["startedAt"])) }
        let reader = rollout
        let (settings, read) = await Task.detached(priority: .userInitiated) { () -> (CodexRollout, CodexRolloutReader?) in
            var reader = reader
            let settings = reader?.read(wanted) ?? CodexRollout()
            return (settings, reader)
        }.value
        rollout = read
        // Its sub-agents' nicknames and outcomes: metadata reads, about a millisecond each.
        let agents = await session.agentThreads(CodexTranslator.agents(in: turns))
        translator.agentThreads.merge(agents) { live, _ in live }
        return await CodexTranslator.replayed(turns, rollout: settings, folder: options.folder, agents: agents)
    }

    /// Models (falling back to the account's default when the configured one isn't offered),
    /// effort, and the `/` menu: Codex's own commands plus its skills.
    package func listModels() async -> [ModelOption]? {
        guard let session, let list = try? await session.models() else { return nil }
        return options(list)
    }

    /// The listed models Codex doesn't hide, each fast tier noted.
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

    /// Codex's own "/" commands, before its skills. Its TUI's /clear starts another thread, which
    /// the app-server has no request for: not listed.
    package nonisolated static let builtinCommands = [
        SlashCommand(name: "plan", description: "Plan mode", hint: "", kind: .command),
        SlashCommand(name: "compact", description: "Summarize the thread to free up context", hint: "", kind: .command),
        SlashCommand(name: "goal", description: "Set a goal Codex keeps working toward until it is done", hint: "[objective|clear]", kind: .command),
        SlashCommand(name: "review", description: "Review the uncommitted changes", hint: "[instructions]", kind: .command),
        SlashCommand(name: "init", description: "Create an AGENTS.md file with instructions for Codex", hint: "", kind: .command),
        .rename,
    ]

    /// A typed "/" command Codex runs itself rather than as a prompt.
    package enum Typed: Equatable {
        case plan, compact
        case rename(String)
        case goal(String), goalShow, goalClear
        /// `review/start`'s target: the uncommitted changes, or the instructions given.
        case review(JSONValue)
        /// Sent as this prompt instead (/init's, as Codex's TUI sends it).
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

    /// The thread's goal as one line, or how to set one.
    package nonisolated static func goalLine(_ goal: JSONValue?) -> String {
        guard let objective = goal?["objective"]?.string else { return "No goal set. Usage: /goal <objective>, or /goal clear" }
        let status = goal?["status"]?.string.map { " (\($0))" } ?? ""
        return "Goal: \(objective)\(status)"
    }

    /// Codex's TUI's /init prompt (codex-cli 0.170.0), word for word.
    package nonisolated static let initPrompt = """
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
        // What the thread runs at; the model's default only when Codex didn't say.
        let running = await session.reasoningEffort
        let effort = options.effort ?? running
            ?? current.flatMap { id in list.first { $0["id"]?.string == id } }?["defaultReasoningEffort"]?.string
        return ChatControls(models: models, model: current, effort: effort, commands: commands)
    }

    // MARK: - Child threads another client runs

    /// After a replay: the child threads it never saw end, as their rollouts say (read with the
    /// replay's lookup). Those that ended end now; those still running are followed.
    private func settleUnfinished() {
        for thread in translator.unfinishedAgents() {
            guard let info = translator.agentThreads[thread], info.path != nil else { continue }
            switch info.outcome() {
            case .finished: translator.agentEnded(thread, .completed, info, source: .fileFinished, via: "replay")
            case .running:
                yield(.agentResumed(id: thread))
                translator.log.resumed("codex", chat: sessionId, agent: thread, via: "replay, rollout still written")
                follow(thread, info)
            case .stopped:  // the replay stops it
                translator.log.status(
                    "codex", chat: sessionId, agent: thread, to: "stopped", source: Self.source(of: info), via: "replay")
            }
        }
        flush()
    }

    /// Why its rollout says it ended: its last turn aborted (a stop's mark), else it went quiet.
    private static func source(of info: CodexAgentThread) -> AgentLog.Source {
        switch info.lastEnd {
        case .completed?: .fileFinished
        case .aborted?: .fileStopMarker
        case nil: .fileStaleness
        }
    }

    /// Its rollout, looked at each second and read again (its last 64 KB) only when it grew,
    /// until its turn ends there or it stays quiet past `AgentOutcome.quietLimit`.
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

    // MARK: - Events

    /// Calls Approve for me's reviewer refused: their cards (`CodexAutoStops`).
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

    /// The plan once this login has gone quiet (`PlanQuietReads`): `account/rateLimits/read` on
    /// this chat's own app-server, no model request; kept as the turn's readings are.
    private func quietRead() async {
        guard let session, let snapshot = await session.rateLimitsSnapshot(account: planAccount) else { return }
        PlanSnapshotLog.shared.append(snapshot)
        options.planWindows?(snapshot)
    }

    private func handle(_ event: CodexEvent) {
        reviewed(event)
        if case .raw("account/rateLimits/updated", let params) = event {
            // The plan's windows as Codex pushed them during a turn: kept for usage attribution,
            // and the usage mark.
            let snapshot = PlanSnapshot.codex(rateLimits: params, account: planAccount, source: "stream")
            PlanSnapshotLog.shared.append(snapshot)
            options.planWindows?(snapshot)
            PlanQuietReads.shared.busy("codex", account: planAccount)
        }
        translator.translate(event)
        flush()
        // As each turn starts: the tier it runs on.
        if case .raw("thread/settings/updated", let params) = event, let settings = params["threadSettings"] {
            reportFast(settings["serviceTier"]?.string)
        }
        if case .turnCompleted(let result) = event {
            KoreUsageRefresh.soon("codex")
            PlanQuietReads.shared.ended("codex", account: planAccount) { [weak self] in await self?.quietRead() }
            // A turn that failed may have left no rollout: the next launch looks for it.
            if result.status == "completed" { unwritten = false }
            saveTitle()
        }
        if case .stderr(let text) = event { stderrTail.append(text) }
        if case .error(let message, false) = event { stderrTail.append("error: \(message)\n") }
        if case .remoteControl(let status, let serverName, _) = event { remoteStatus(status, serverName: serverName) }
        if case .exited(let status) = event {
            // The link went with the app-server; the next launch makes it again.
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

    /// What the running app-server wrote to stderr, for its exit line.
    private var stderrTail = StderrTail()

    /// How the app-server ended, once it has (one Kore ended takes up to its close grace).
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
            // A command's own news: the lists after it start again from the shortest wait.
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
                // Kept for a resumed chat, by Codex's turn id: shell edits are in no item.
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

    /// How a child started, from its thread's metadata (`forkedFromId`): one read, no turns.
    private func readKind(_ id: String) {
        guard let session else { return }
        Task { [weak self] in
            guard let forked = await session.agentForked(id) else { return }
            self?.yield(.agentKind(id: id, forked ? .fork : .fresh))
        }
    }

    // MARK: - Actions

    /// Kore's ids for the messages sent in this run → the turns they started: a row's id is
    /// Kore's (`send`'s `id`), a turn's is Codex's.
    private var sentTurns: [String: String] = [:]

    /// Arsenal's change, for the next message (`send`).
    private var turnNote: String?

    package func noteNextTurn(_ note: String) { turnNote = note }

    package func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        var text = text
        let typed = files.isEmpty ? Self.typed(text) : nil
        // The Codex extension's /plan is a local toggle: nothing is sent.
        if typed == .plan {
            await setPlanMode(!options.planMode)
            return false
        }
        try await start()
        guard let session else { return false }
        // Its own slash commands map to RPCs (as in t3code, and Codex's TUI); anything else is a prompt.
        switch typed {
        case .compact:
            translator.compactRequested = true
            try await session.compact()
            return true
        case .rename(let name):
            // The Codex TUI's /rename: the thread's name, set as Kore's own rename sets it.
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
            // A turn of its own on this thread; its findings come as the turn's answer.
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
        // Kore's note joins the thread's history as a developer message, seen from this turn and
        // in no Codex view (`thread/inject_items`).
        if let note = turnNote {
            turnNote = nil
            try? await session.inject([["type": "message", "role": "developer", "content": [["type": "input_text", "text": .string(note)]]]])
        }
        let input: JSONValue =
            files.isEmpty
            ? [["type": "text", "text": .string(text), "text_elements": []]]
            // A text file goes whole (`fileNote`): read off the main actor, as Claude's are.
            : await Task.detached { Attachments.codexInput(text: text, files: files, media: await AttachedMedia.read(files)) }.value
        if let queued {
            // While a turn runs, the message joins it (`turn/steer`); otherwise it's the next turn.
            if await session.activeTurnId != nil {
                translator.queuedRequest(queued)
                log.queue("send", "codex", chat: sessionId, id: queued, via: "steer")
                do {
                    let turn = try await session.steer(input: input, clientId: queued)
                    translator.queuedAccepted(queued, turn: turn)
                    flush()
                    return true
                } catch {
                    // The turn may have ended meanwhile. Keep this id waiting through fallback.
                }
            }
            log.queue("send", "codex", chat: sessionId, id: queued, via: "start")
            // An active turn can appear between the check above and turn/start. In that case
            // Codex steers it without another turn/started; match its user-message receipt.
            translator.queuedRequest(queued, startsTurn: true)
        }
        // Snapshot before Codex can edit anything; the turn itself opens on turn/started.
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
            // Run once: Codex's own one retry of the denied action; Deny: the card goes.
            guard let card = stops.take(approvalID), card.refusal == nil, case .allow = decision, let session else { return }
            do { try await session.approveDenied(card.event) } catch { yield(.notice("Couldn't let it run once: \(Chat.reason(error))")) }
            return
        }
        guard let request = translator.request(approvalID), let session else { return }
        try? await session.respond(to: request, Self.decision(decision, for: request))
    }

    /// What an answer tells Codex. Always allow is Codex's own: its proposed prefix rule for a
    /// command, else the session's.
    package static func decision(_ decision: Decision, for request: CodexApproval) -> CodexDecision {
        switch decision {
        case .allow, .approvePlan: .accept
        case .allowAlways: request.kind == .command ? request.proposedAmendment.map { .acceptWithAmendment($0) } ?? .acceptForSession : .acceptForSession
        case .deny, .keepPlanning: .decline
        case .answers(let answers): .answers(answers)
        }
    }

    /// `thread/compact/start`: Codex runs it as a turn of its own (a `contextCompaction` item).
    /// It takes no instructions.
    package func compact(instructions: String) async throws {
        try await start()
        guard let session else { return }
        translator.compactRequested = true
        try await session.compact()
        // `thread/compact/start` takes no instructions: said, not dropped unseen.
        if !instructions.isEmpty { yield(.notice("Codex compacts without instructions, so yours weren't used")) }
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
            // Clear an unsupported tier before selecting the model; on refusal keep the old
            // model. The preference survives the standard-speed model for switching back.
            try await session.setServiceTier(fastTier(id))
            options.fastMode = true
            reportFast(await session.serviceTier)
        } else if session == nil, options.fastMode == nil, fastReported == true {
            // Picked while its CLI rests: the preference survives as above, for the next launch.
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
        // Kept for a launch again (a fresh thread starts on it too).
        options.effort = level
        await session?.setEffort(level)
    }

    /// The thread's service tier, from the next turn; kept for a launch again.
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

    /// Once, with one retry (the extension's: a thread just started can say its rollout is empty).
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
            // Then a model's title in its place, as Claude's chats get, unless renamed meanwhile.
            guard let model, let title = await session.generateTitle(from: prompt, model: model), customName == nil else { return }
            try? await session.rename(title)
            yield(.titleChanged(title))
        }
    }

    // MARK: - Commands

    /// While a terminal that outlived its turn runs: each owning thread's list, at once, then
    /// every 2 s while a pane shows them, else 10 s, 30 s, 60 s and at most 2 min apart while
    /// nothing changes (a change, a command's event or the pane opening starts over at 10 s).
    /// Nothing is read while nothing runs.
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
                    // An older CLI without the experimental list leaves the rows to their items.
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
        // Its `item/completed` follows; one that had already ended is done.
        if !terminated {
            translator.stopRefused(id)
            translator.commandGone(id)
            flush()
        }
    }

    package func watchCommands(_ closely: Bool) async {
        let opened = closely && !watching
        watching = closely
        // A pane opening reads at once, whatever the wait was.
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
        // Its own sub-agents and last words, as an older page's are: the live mode stays.
        translator.adopt(history.carried, history: true)
        return history.events
    }

    /// The turns before the message's turn, forked by the new tab's own app-server when it opens
    /// (`thread/fork` through the turn before; a thread forked here would stay this process's to
    /// write); the message itself goes in the new tab's composer.
    package func fork(message id: String?, text: String) async throws -> ForkStart {
        try await start()
        guard let session, let thread = sessionId else { return .fresh }
        let found = try await locate(session, thread, id: id, text: text)
        // The thread's first turn: nothing comes before it.
        return found.before.map { .pending(ForkPoint(from: thread, at: $0)) } ?? .fresh
    }

    /// A message's turn, the one before it, and the turns after it.
    private struct Located {
        let turn: String
        let later: [String]
        var before: String?
    }

    /// The turn holding a message: by its id (a turn's, or the one Kore sent it with), else by
    /// its text where only one turn has it (of two "yes", the text can't say which was meant).
    /// Read a page at a time from the end: a long thread's turns are never read whole for an id.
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

    /// The newest turn `match` accepts. `unique`: every turn is read, and a second one accepted
    /// throws `ForkError.ambiguous`.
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

    /// Opens the thread. The app-server before this one can still hold it for a moment (a reload
    /// right after a rollback): Codex says so, and a refusal that way isn't its last word.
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

    /// A turn holding this message as sent.
    private static func sent(_ text: String) -> (JSONValue) -> Bool {
        { turn in
            (turn["items"]?.array ?? []).contains { item in
                item["type"]?.string == "userMessage"
                    && (item["content"]?.array ?? []).compactMap { $0["text"]?.string }.filter { !Attachments.isFileNote($0) }
                        .joined(separator: "\n") == text
            }
        }
    }

    /// Cut back in place (`thread/revert`): the same thread goes on from the turn before. What
    /// the reverted turns started and still runs (terminals that outlived them, child threads)
    /// stops first: it would go on into a history that no longer has it.
    package func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        // One at a time (two devices at once): each reverts the thread as the one before left it.
        try await rollbacks.run { [self] in try await revert(message: id, text: text) }
    }

    /// Rollbacks in the order asked (`rollback`).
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
        // The cut turns' files wait for a restore (`FileHistory`).
        FileHistory.of(thread).cut(key: found.turn)
        let page = try await session.turns(of: thread, limit: Self.pageTurns)
        earlierFrom = page.earlier
        rollout = await session.rolloutPath.map(CodexRolloutReader.init)
        let replayed = await replay(page.turns, session)
        translator.adopt(replayed.carried)
        return (replayed.events, page.earlier != nil)
    }

    /// Through the thread's last turn (`thread/fork`'s `lastTurnId` keeps turns through it):
    /// only the newest page is read, one turn without its items.
    package func forkAtEnd() async throws -> ForkStart {
        try await start()
        guard let session, let thread = sessionId else { return .fresh }
        let newest = try await session.turns(of: thread, before: nil, limit: 1, view: .notLoaded)
        guard let last = newest.turns.last?["id"]?.string else { return .fresh }
        return .pending(ForkPoint(from: thread, at: last))
    }

    /// The ten turns before the ones shown.
    package func earlier() async -> (events: [ChatEvent], more: Bool)? { await earlier(turns: Self.pageTurns) }

    /// Read a page at a time with only the messages in each turn (`summary`), no tool output.
    package func earlierMessages() async -> [EarlierMessage] {
        guard let cursor = earlierFrom else { return [] }
        return await earlierMessages(before: cursor)
    }

    /// Only with its app-server up (no CLI is started for this): the page of turns from the
    /// thread's end through the message's says where the turns before it go on.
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

    /// A page read as `earlier(turns:)` reads it, nothing adopted or moved.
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
        // An older page is history only: it starts from no mode and leaves the live one alone.
        let replayed = await replay(older.turns, session)
        translator.adopt(replayed.carried, history: true)
        return (replayed.events, older.earlier != nil)
    }

    package var observedAgents: Set<String> { observed }

    /// Coalesced across rapid switches; cancellation of an obsolete chat task never skips
    /// waiting for its old child, and external file observers keep their actual lifecycle.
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
        // A new account may resume what the last one couldn't.
        refused = nil
        await end(reason: reason)
        // A chat that's remotely controlled comes back at once, for its remote side.
        if remoteWanted { Task { try? await start() } }
    }

    package func rest() async -> Bool {
        guard session != nil, starting == nil, !remoteWanted else { return false }
        await end(reason: "idle")
        return true
    }

    /// The process ends, saying nothing to the chat: the next `start()` launches it again.
    private func end(reason: String) async {
        guard let session else { return }
        log.relaunch("codex", chat: sessionId, reason: reason)
        // Its terminals, and the child threads it ran, end with its process.
        translator.relaunched()
        translator.cliExited(observed: observedAgents)
        flush()
        terminalPoll?.cancel()
        terminalPoll = nil
        // Its exit isn't the chat's news: the pump goes first.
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
