import AgentTools
import CoreFoundation
import Foundation
import KoreCore
import KoreUI
import src

/// The scripted CLI (phase 12, package C): a `ChatBackend` that answers each call with its
/// chat's `CLIScript`, the storylines' default CLI. Each event goes out on a main run-loop pass
/// of its own, with no timers (unless the script sets a `rate`), so a storyline's waits see
/// every event in order. Everything Kore asks of it is in `log`, for checks.
@MainActor
package final class ScriptedBackend: ChatBackend {
    package let events: AsyncStream<ChatEvent>
    private let sink: AsyncStream<ChatEvent>.Continuation
    package let provider: String
    package let options: BackendOptions
    private let script: CLIScript
    /// Kept alive by its chats: a turn still playing outlives a reset.
    private let world: ScriptedWorld

    /// Every call Kore made, in order.
    package private(set) var log: [Call] = []
    /// A question card's answers, by approval id.
    package private(set) var answers: [String: [String: [String]]] = [:]
    package private(set) var sessionId: String?
    /// Kore's file guard (a helper chat): `.bash` beats ask first for what deletes or replaces files.
    package private(set) lazy var guardFiles = options.guardFiles

    /// Text deltas a second (`CLIScript.feed`); nil: one a run-loop pass.
    var rate: Double?
    private var started = false
    /// A full reset used: the account reads as `afterReset` from then on.
    private var reset = false
    package private(set) var closed = false
    private var sends = 0
    /// A rename before the fork was made: the name it's listed under once it is.
    private var forkTitle: String?
    /// The turn being played, the last tool or text in it, and the tools still running.
    private var turn: TurnID?
    private var lastItem: String?
    private var openTools: [String] = []
    private var interrupted = false
    /// A `compact()` is playing: a Stop ends it as it ends a turn.
    private var compacting = false
    /// The process under the playing turn was ended (`relaunch`): what it would still say is lost.
    private var silenced = false
    /// Sends made while a turn ran, not yet taken into one.
    private var queued: [(id: String, text: String)] = []
    /// Calls no `.wait` has taken yet, and the wait that's blocked.
    private var pending: [Call] = []
    private var waiter: (call: Call, resume: CheckedContinuation<Call, Never>)?
    /// Turns play one after another.
    private var playing: Task<Void, Never>?
    /// What a resume or a fork of this session replays: every event, with streamed text whole.
    private var history: [ChatEvent] = []
    /// Files the playing turn's edits changed, reported when it ends.
    private var turnFiles: [FileChange] = []
    /// For a restore (`FileHistory`), as the real backends keep it: each file the turn edited as it
    /// was before, and the message that started the turn.
    private var turnBefore: [String: Data?] = [:]
    private var turnMessage: String?
    /// What each sub-agent said, for its card.
    private var agentEvents: [String: [ChatEvent]] = [:]

    init(provider: String, options: BackendOptions, script: CLIScript, world: ScriptedWorld) {
        self.provider = provider
        self.options = options
        self.script = script
        self.world = world
        (events, sink) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    // MARK: - ChatBackend

    private var relaunched = false
    /// The mode it's in.
    private lazy var mode = options.mode
    /// A launch held by `holdLaunch`: a start meanwhile waits for it, as the real backends' do.
    private var launching: Task<Void, Never>?
    private var historyShown = false
    /// Starts failed so far (`failedStarts`).
    private var startFailures = 0
    /// Remote control is on: a start after a relaunch links it again, as the real CLIs' backends do.
    private var remoteOn = false

    package func start() async throws {
        if relaunched {
            relaunched = false
            log.append(.restarted)
            if remoteOn {
                log.append(.setRemoteControl(true))
                sink.yield(.remoteControl(RemoteControl(state: .connected, place: provider == "claude" ? "claude.ai/code" : "acme-mac")))
            }
        }
        if let launching { return await launching.value }
        guard !started else { return }
        world.launched(provider: provider, folder: options.folder, restricted: options.restricted?() ?? false)
        // A resumed chat's history (a fork's: the original's, to its fork point) shows once,
        // whether or not the CLI then comes up.
        if !historyShown {
            historyShown = true
            if let fork = options.fork {
                history = world.history(of: fork.from, through: fork.at)
                sink.yield(.replayed(history))
            } else if let resume = options.resume {
                history = world.sessions[resume.id] ?? []
                sink.yield(.replayed(history))
                sink.yield(.earlierHistory(world.earlier[resume.id] != nil))
            }
        }
        if startFailures < script.failedStarts {
            startFailures += 1
            log.append(.startFailed)
            throw CLIExecutable.ExitedAtStart(name: provider, status: 1, output: script.startError)
        }
        started = true
        // A fork also names the session it came from as `resume` (`Workspace.fork`): the fork wins.
        if let fork = options.fork {
            // Claude's fork takes the id Kore gives it (`--session-id`); Codex names its thread.
            sessionId = (provider == "claude" ? fork.id : nil) ?? world.newSession(provider)
            if let title = options.forkTitle { sink.yield(.titleChanged(title)) }
            // Codex makes the fork's thread, named, as it opens; Claude on its first message.
            if provider == "codex", let sessionId { world.list(sessionId, provider: provider, folder: options.folder, title: options.forkTitle ?? "") }
        } else if let resume = options.resume {
            sessionId = resume.id
        } else {
            sessionId = world.newSession(provider)
        }
        if let sessionId { sink.yield(.sessionIdentified(sessionId)) }
        world.sessions[sessionId ?? ""] = history
        if script.holdLaunch, options.resume != nil {
            let launch = Task {
                _ = await self.waitFor(.release)
                self.log.append(.launched)
            }
            launching = launch
            await launch.value
            launching = nil
        }
        let beats = script.start
        enqueue { await $0.play(beats) }
    }

    package func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        try await start()
        if let queued, turn != nil {
            log.append(.queued(text))
            self.queued.append((queued, text))
            offer(.queued(text))
            return true
        }
        // Queued while a turn ran, it got here as that turn ended: it starts the next turn, said
        // so under its id (Claude's `startQueuedTurn`, Codex's turn/start with it as clientId).
        if let queued {
            log.append(.queued(text))
            let index = sends
            sends += 1
            record(.userMessage(text: text, attachments: [], id: queued))
            enqueue { await $0.playTurn($0.script(for: index), queued: (queued, ToolID.make())) }
            return true
        }
        log.append(.send(text))
        if options.fork != nil, let sessionId {
            world.list(sessionId, provider: provider, folder: options.folder, title: forkTitle ?? options.forkTitle ?? text)
        }
        let index = sends
        sends += 1
        let sent = files.map { SentAttachment(name: $0.name, kind: $0.kind, url: $0.url, image: nil) }
        record(.userMessage(text: text, attachments: sent, id: id ?? "m\(index)"))
        enqueue { await $0.playTurn($0.script(for: index), queued: nil) }
        return true
    }

    /// Ends the playing turn at its next beat, or at once when it's waiting.
    package func interrupt() async {
        log.append(.interrupt)
        guard turn != nil || compacting, !script.deaf else { return }
        interrupted = true
        offer(.interrupt)
    }

    package func respond(to approvalID: String, _ decision: Decision) async {
        let allowed: Bool =
            switch decision {
            case .allow, .allowAlways, .approvePlan, .answers: true
            case .deny, .keepPlanning: false
            }
        if case .answers(let given) = decision { answers[approvalID] = given }
        log.append(.respond(approval: approvalID, allowed: allowed))
        offer(.respond(approval: approvalID, allowed: allowed))
    }

    package func setMode(_ id: String) async throws {
        log.append(.setMode(id))
        // Every Claude launch can go into Full access in place, mid-turn too, unless Kore runs as
        // root (`ClaudeBackend.setMode`).
        if provider == "claude", id == ClaudeModes.fullAccess, options.bypassRefusedAsRoot {
            throw ClaudeBackend.FullAccessRefused(description: ClaudeBackend.fullAccessAsRoot)
        }
        mode = id
        sink.yield(.modeChanged(ModeChange(mode: id, previous: nil, source: .user, at: Date())))
    }

    package func setPlanMode(_ on: Bool) async {
        log.append(.setPlanMode(on))
        sink.yield(.planModeChanged(PlanModeChange(on: on, source: .user, at: Date())))
    }

    package func setModel(_ id: String) async throws { log.append(.setModel(id)) }
    package func setEffort(_ level: String) async { log.append(.setEffort(level)) }

    package func noteNextTurn(_ note: String) { log.append(.note(note)) }

    /// As both CLIs answer: the setting took.
    package func setFastMode(_ on: Bool) async throws {
        log.append(.setFastMode(on))
        sink.yield(.fastModeChanged(FastModeReport(on: on, offered: nil)))
    }

    package func rename(_ title: String) async throws {
        log.append(.rename(title))
        // A fork not made yet takes the name when it's made (as `ClaudeBackend` does).
        forkTitle = title
        if let sessionId { world.retitle(sessionId, title) }
        sink.yield(.titleChanged(title))
    }

    package var observedAgents: Set<String> { script.observedAgents }

    package func stopAgent(_ id: String) async {
        log.append(.stopAgent(id))
        guard !script.deaf else { return }
        if offer(.stopAgent(id)) { return }
        sink.yield(.agentFinished(id: id, .stopped, result: nil))
    }

    /// As both CLIs answer: the command ends, stopped by Kore.
    package func stopCommand(_ id: String) async throws {
        log.append(.stopCommand(id))
        guard !script.deaf else { return }
        if offer(.stopCommand(id)) { return }
        sink.yield(.commandEnded(id: id, .stopped(by: .user), at: Date()))
    }

    package func backgroundCommand(_ id: String) async throws {
        log.append(.backgroundCommand(id))
        if offer(.backgroundCommand(id)) { return }
        sink.yield(.commandChanged(id: id, .backgrounded(at: Date())))
    }

    package func agentHistory(_ id: String) async -> [ChatEvent] { script.agents[id] ?? agentEvents[id] ?? [] }

    package func fork(message id: String?, text: String) async throws -> ForkStart {
        log.append(.fork(message: id))
        guard let sessionId else { return .fresh }
        let index = try message(id, text)
        let first = history.firstIndex { if case .userMessage = $0 { true } else { false } }
        if index == first { return .fresh }
        world.sessions[sessionId] = history
        return .pending(ForkPoint(from: sessionId, at: String(index)))
    }

    /// A message's place in the history (a user's or a peer's), as the real backends find it: by
    /// its id, else by its text where only one message has it.
    private func message(_ id: String?, _ text: String) throws -> Int {
        func said(_ event: ChatEvent) -> (id: String?, text: String)? {
            switch event {
            case .userMessage(let body, _, let id), .peerMessage(_, let body, _, let id): (id, body)
            default: nil
            }
        }
        if let id, let index = history.indices.last(where: { said(history[$0])?.id == id }) { return index }
        let matches = history.indices.filter { !text.isEmpty && said(history[$0])?.text == text }
        guard let index = matches.first else { throw ScriptedError.noSuchMessage(id ?? text) }
        guard matches.count == 1 else { throw ScriptedError.ambiguous(text) }
        return index
    }

    package func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        try await start()
        log.append(.rollback(message: id))
        if script.holdRollback { _ = await waitFor(.release) }
        let index = try message(id, text)
        // The cut turns' files wait for a restore, found by the cut message's id.
        if let sessionId, case .userMessage(_, _, let cutAt?) = history[index] { FileHistory.of(sessionId).cut(message: cutAt) }
        history = Array(history[..<index])
        if let sessionId { world.sessions[sessionId] = history }
        (notHeld, heldFrom) = (nil, 0)
        return (history, false)
    }

    package func setFileGuard(_ on: Bool) async { guardFiles = on }

    /// The card Claude's ask makes when Kore's hook asks about `command`: the real translator's.
    static func deleteCard(_ command: String, reason: String, folder: URL) -> Approval {
        let request: JSONValue = .object([
            "subtype": "can_use_tool", "tool_name": "Bash", "input": .object(["command": .string(command)]), "tool_use_id": .string(ToolID.make()),
            "decision_reason_type": "hook", "decision_reason": .string(reason), "decision_reason_hook_event": "PreToolUse",
        ])
        let translator = ClaudeTranslator(folder: folder, sessionId: nil)
        translator.translate(.permissionRequest(PermissionRequest(id: "delete-" + ToolID.make(), request)))
        let card = translator.take().events.lazy.compactMap { if case .approvalRequested(let a) = $0 { a } else { nil } }.first
        return card ?? Approval(id: "delete-" + ToolID.make(), title: reason, detail: nil, body: nil, canAlwaysAllow: false, questions: [])
    }

    /// Runs a scripted Bash line in the chat's folder: its output.
    static func run(_ command: String, in folder: URL) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = folder
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        guard (try? process.run()) != nil else { return "" }
        process.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    package func restorePlan() async -> FileRestorePlan? { await TurnFiles.plan(session: sessionId, folder: options.folder) }
    package func restoreFiles() async -> FileRestorePlan? { await TurnFiles.restore(session: sessionId, folder: options.folder) }

    /// The turn's files, kept as the real backends keep them (`TurnFiles`): a copy of each before.
    private func keepTurn(_ turn: TurnID, session: String) {
        let history = FileHistory.of(session)
        let files = turnBefore.keys.sorted().map { path in
            let before: TurnFileRecord.Before = turnBefore[path].flatMap { $0 }.map { history.keep($0).map { .kept($0) } ?? .none } ?? .absent
            return TurnFileRecord.File(path: FileRestore.real(path), before: before, after: FileRestore.hash(path))
        }
        history.append(TurnFileRecord(key: turn, message: turnMessage, at: .now, files: files))
        turnBefore = [:]
    }

    package func forkAtEnd() async throws -> ForkStart {
        log.append(.fork(message: nil))
        guard let sessionId else { return .fresh }
        world.sessions[sessionId] = history
        return .pending(ForkPoint(from: sessionId, at: String(history.count)))
    }

    /// What's before the rows the chat holds, once some left memory; until then, the session's
    /// earlier page. And where in `history` the rows it holds begin.
    private var notHeld: [ChatEvent]?
    private var heldFrom = 0

    private var older: [ChatEvent] { notHeld ?? sessionId.flatMap { world.earlier[$0] } ?? [] }

    package func earlier() async -> (events: [ChatEvent], more: Bool)? { await earlier(turns: 10) }

    package func earlier(turns: Int) async -> (events: [ChatEvent], more: Bool)? {
        let all = older
        guard !all.isEmpty else { return nil }
        log.append(.earlier)
        let starts = all.indices.filter { if case .userMessage = all[$0] { true } else { false } }
        let start = starts.count > turns ? starts[starts.count - turns] : 0
        notHeld = Array(all[..<start])
        heldFrom = max(heldFrom - (all.count - start), 0)
        return (Array(all[start...]), start > 0)
    }

    package func earlierMessages() async -> [EarlierMessage] { Self.messages(in: older) }

    /// Pages of what isn't held for find, by "o<n>": the first n events of `older`.
    package func history(before cursor: String?, turns: Int) async -> HistoryPage? {
        let all = older
        let end = cursor.flatMap { $0.hasPrefix("o") ? Int($0.dropFirst()) : nil } ?? all.count
        guard end > 0, end <= all.count else { return nil }
        let starts = all[..<end].indices.filter { if case .userMessage = all[$0] { true } else { false } }
        let start = starts.count > turns ? starts[starts.count - turns] : 0
        return HistoryPage(events: Array(all[start..<end]), earlier: start > 0 ? "o\(start)" : nil)
    }

    private static func messages(in events: [ChatEvent]) -> [EarlierMessage] {
        let texts = events.compactMap { event -> String? in
            if case .userMessage(let text, _, _) = event { return text }
            return nil
        }
        return texts.indices.map { EarlierMessage(text: texts[$0], turns: texts.count - $0) }
    }

    package func unloadPoint(message id: String?, text: String) async -> UnloadPoint? {
        guard !script.unreadable, let index = try? message(id, text), index >= heldFrom else { return nil }
        return UnloadPoint(earlier: String(index), messages: Self.messages(in: older + history[heldFrom..<index]))
    }

    package func unloaded(to earlier: String) {
        // Find read the pages after `o<n>` in: what isn't held ends there.
        if earlier.hasPrefix("o"), let end = Int(earlier.dropFirst()) {
            let all = older
            notHeld = Array(all.prefix(end))
            heldFrom = max(heldFrom - (all.count - end), 0)
            return
        }
        guard let index = Int(earlier) else { return }
        notHeld = older + history[heldFrom..<index]
        heldFrom = index
    }

    package func listModels() async -> [ModelOption]? {
        log.append(.listModels)
        return world.modelLists[provider]
    }

    package func usage() async throws -> PlanReading {
        log.append(.usage)
        switch script.usage {
        case .claude(let account, let usage): return PlanReading.claude(account: account, usage: usage)
        case .codex(let account, let rateLimits, _, let after):
            return PlanReading.codex(account: account, rateLimits: reset ? after ?? rateLimits : rateLimits)
        case .fails(let said): throw ScriptedAccounts.failure(provider, said)
        case nil: throw ScriptedError.noUsage
        }
    }

    /// From the run's own files (a storyline writes them), as Kore works it out.
    package func koreShares(for reading: PlanReading) async -> KoreShares? {
        let cli = provider
        return await Task.detached(priority: .utility) { await KoreUsage.shared.shares(for: reading, cli: cli) }.value
    }

    /// Never a real credit: the script's answer, as Codex sends it.
    package func useReset(credit: String?, attempt: UUID) async throws -> PlanResetOutcome {
        log.append(.useReset(credit: credit))
        guard case .codex(_, _, let consume?, _) = script.usage else { throw ScriptedError.noUsage }
        let outcome = PlanResetOutcome(consume)
        if outcome == .reset { reset = true }
        return outcome
    }

    package func compact(instructions: String) async throws {
        log.append(.compact)
        let beats = script.compact
        enqueue { backend in
            backend.compacting = true
            backend.interrupted = false
            await backend.play(beats)
            backend.compacting = false
            backend.interrupted = false
        }
    }

    /// Remote control: on, the link is up at once, and the script's remote side plays.
    package func setRemoteControl(_ on: Bool) async throws {
        try await start()
        log.append(.setRemoteControl(on))
        remoteOn = on
        guard on else {
            sink.yield(.remoteControl(nil))
            return
        }
        sink.yield(.remoteControl(RemoteControl(state: .connected, place: provider == "claude" ? "claude.ai/code" : "acme-mac")))
        let beats = script.remote
        if !beats.isEmpty { enqueue { await $0.playTurn(beats, queued: nil) } }
    }

    /// The account is changing: remote control ends, said once in the chat.
    package func endRemoteForAccountChange() {
        guard remoteOn else { return }
        remoteOn = false
        log.append(.setRemoteControl(false))
        sink.yield(.remoteControl(nil))
        sink.yield(.notice(remoteEndedForAccount))
    }

    /// The account changed: the process would end here and start again at the next send.
    package func relaunch(reason: String) async {
        log.append(.relaunch)
        relaunched = true
        // A turn still playing dies with the process, saying nothing more.
        guard turn != nil else { return }
        silenced = true
        interrupted = true
        offer(.interrupt)
    }

    /// Lets a script held at `.wait(.release)` go on.
    package func release() {
        log.append(.release)
        offer(.release)
    }

    package func close() async {
        closed = true
        playing?.cancel()
        waiter?.resume.resume(returning: .interrupt)
        waiter = nil
        sink.finish()
    }

    // MARK: - Playing

    private func enqueue(_ work: @escaping @MainActor (ScriptedBackend) async -> Void) {
        let previous = playing
        playing = Task { [weak self] in
            await previous?.value
            guard let self, !self.closed else { return }
            await work(self)
        }
    }

    /// The nth send's beats: the script's nth turn, or its last past the end.
    private func script(for index: Int) -> [Beat] {
        script.turns.indices.contains(index) ? script.turns[index] : script.turns.last ?? CLIScript.reply("OK")
    }

    /// One turn's beats. A Stop ends it as interrupted, with its running tools stopped and the
    /// messages queued behind it dropped (as Claude's Stop does); a message queued and not taken
    /// into it starts the next turn.
    private func playTurn(_ beats: [Beat], queued delivery: (id: String, turn: TurnID)?) async {
        turn = delivery?.turn ?? ToolID.make()
        turnMessage = delivery?.id ?? history.last { if case .userMessage = $0 { true } else { false } }.flatMap {
            if case .userMessage(_, _, let id) = $0 { id } else { nil }
        }
        turnBefore = [:]
        lastItem = nil
        interrupted = false
        silenced = false
        if let delivery { await emit(.queuedMessage(id: delivery.id, .nextTurn(delivery.turn))) }
        let finished = await play(beats)
        if !finished {
            for tool in openTools { await emit(.toolStopped(id: tool)) }
            openTools = []
            for message in queued { await emit(.queuedMessage(id: message.id, .dropped)) }
            queued = []
            await emit(.turnFinished(turn, .interrupted, duration: nil))
        }
        if let turn, !turnFiles.isEmpty { await emit(.turnChanges(turn, FileChange.mergedByPath(turnFiles))) }
        if let turn, let sessionId { keepTurn(turn, session: sessionId) }
        turnFiles = []
        turn = nil
        guard !queued.isEmpty else { return }
        let next = queued.removeFirst()
        let index = sends
        sends += 1
        record(.userMessage(text: next.text, attachments: [], id: next.id))
        await playTurn(script(for: index), queued: (next.id, ToolID.make()))
    }

    /// Plays beats in order. False when a Stop cut them short.
    @discardableResult
    private func play(_ beats: [Beat]) async -> Bool {
        for beat in beats {
            if closed { return false }
            if interrupted { return false }
            switch beat {
            case .event(let event):
                await emit(event)
            case .stream(let kind, let text, let chunk, let agent):
                let block = ToolID.make()
                var rest = Substring(text)
                while !rest.isEmpty {
                    if interrupted || closed { break }
                    sink.yield(.text(block, kind, String(rest.prefix(chunk)), agent: agent))
                    rest = rest.dropFirst(chunk)
                    await pace(text: true)
                }
                record(.text(block, kind, String(text.dropLast(rest.count)), agent: agent))
                if agent == .main { lastItem = block }
            case .startTurn:
                await emit(.turnStarted(turn ?? ToolID.make(), origin: .user, at: Date()))
            case .remotePrompt(let text):
                let id = turn ?? ToolID.make()
                await emit(.turnStarted(id, origin: .user, at: Date()))
                await emit(.userMessage(text: text, attachments: [], id: id))
            case .finishTurn(let outcome):
                await emit(.turnFinished(turn, outcome, duration: nil))
            case .refuse(let refusal):
                if let turn { await emit(.refused(turn, refusal)) }
            case .tool(let name, let detail, let output, let isError, let wait):
                let id = ToolID.make()
                await emit(.toolStarted(ToolCall(id: id, name: name, detail: detail)))
                lastItem = id
                openTools.append(id)
                if let wait, await waitFor(wait) == .interrupt { return false }
                openTools.removeAll { $0 == id }
                await emit(.toolFinished(id: id, output: output, isError: isError))
            case .wait(let call):
                // Waiting for the Stop itself: the turn goes on with what follows it.
                if await waitFor(call) == .interrupt, call == .interrupt { interrupted = false }
            case .approval(let approval, let allow, let deny):
                await emit(.approvalRequested(approval))
                let answer = await waitFor(.respond(approval: approval.id, allowed: true))
                guard case .respond(_, let allowed) = answer else { return false }
                if !(await play(allowed ? allow : deny)) { return false }
            case .takeQueued:
                if queued.isEmpty { _ = await waitFor(.queued("")) }
                guard !queued.isEmpty else { continue }
                let message = queued.removeFirst()
                record(.userMessage(text: message.text, attachments: [], id: message.id))
                sends += 1
                await emit(.queuedMessage(id: message.id, .inTurn(after: lastItem)))
            case .bash(let command):
                let id = ToolID.make()
                if guardFiles, let found = HelperFileGuard.check(command, cwd: options.folder.path) {
                    let card = Self.deleteCard(command, reason: HelperFileGuard.reason(found), folder: options.folder)
                    await emit(.approvalRequested(card))
                    let answer = await waitFor(.respond(approval: card.id, allowed: true))
                    guard case .respond(_, let allowed) = answer else { return false }
                    if !allowed {
                        await emit(.toolStarted(ToolCall(id: id, name: "Bash", detail: command)))
                        await emit(.toolFinished(id: id, output: ClaudeTranslator.deniedCall, isError: true))
                        lastItem = id
                        continue
                    }
                }
                await emit(.toolStarted(ToolCall(id: id, name: "Bash", detail: command)))
                lastItem = id
                let output = Self.run(command, in: options.folder)
                await emit(.toolFinished(id: id, output: output, isError: false))
            case .fileEdit(let path, let content):
                let id = ToolID.make()
                let file = options.folder.appendingPathComponent(path)
                await emit(.toolStarted(ToolCall(id: id, name: "Edit", detail: path, path: file.path)))
                lastItem = id
                if turnBefore[file.path] == nil { turnBefore[file.path] = .some(FileManager.default.contents(atPath: file.path)) }
                let changes = Self.write(content, to: file, in: options.folder)
                if !changes.isEmpty { await emit(.fileChanged(toolId: id, changes)) }
                turnFiles += changes
                await emit(.toolFinished(id: id, output: nil, isError: false))
            case .agent(let id, let name, let says, let result):
                let info = AgentInfo(id: id, parent: .main, toolId: lastItem, name: name, type: nil, model: nil, prompt: nil, background: false)
                await emit(.agentSpawned(info))
                let block = ToolID.make()
                var rest = Substring(says)
                while !rest.isEmpty, !interrupted, !closed {
                    sink.yield(.text(block, .answer, String(rest.prefix(8)), agent: .sub(id)))  // not a short id
                    rest = rest.dropFirst(8)
                    await pace(text: true)
                }
                let said = ChatEvent.text(block, .answer, says, agent: .sub(id))
                record(said)
                agentEvents[id, default: []].append(said)
                await emit(.agentFinished(id: id, .completed, result: result))
            case .context(let used, let window):
                await emit(.contextUsage(ContextUsage(used: used, window: window, autoCompacts: true, at: Date())))
            case .compaction(let auto, let summary, let hold):
                await emit(.compactionStarted(auto: auto))
                if hold, await waitFor(.release) == .interrupt {
                    // Cancelled as both CLIs report it: a failure, nothing compacted.
                    await emit(.compactionFailed("Compaction canceled."))
                    return false
                }
                await emit(.compacted(at: Date(), auto: auto))
                await emit(.compactionSummary(summary))
            }
        }
        return !interrupted
    }

    /// Writes the file and returns its change, as a git diff of it would show.
    private static func write(_ content: String, to file: URL, in folder: URL) -> [FileChange] {
        let old = try? String(contentsOf: file, encoding: .utf8)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? content.write(to: file, atomically: true, encoding: .utf8)) != nil else { return [] }
        let relative = String(file.path.dropFirst(folder.path.count + 1))
        let before = old.map { $0.split(separator: "\n", omittingEmptySubsequences: false).dropLast($0.hasSuffix("\n") ? 1 : 0) } ?? []
        let after = content.split(separator: "\n", omittingEmptySubsequences: false).dropLast(content.hasSuffix("\n") ? 1 : 0)
        var diff = "diff --git a/\(relative) b/\(relative)\n"
        diff += old == nil ? "new file mode 100644\n--- /dev/null\n" : "--- a/\(relative)\n"
        diff += "+++ b/\(relative)\n@@ -\(before.isEmpty ? 0 : 1),\(before.count) +1,\(after.count) @@\n"
        diff += before.map { "-\($0)\n" }.joined() + after.map { "+\($0)\n" }.joined()
        return UnifiedDiff.files(diff, root: folder)
    }

    private func emit(_ event: ChatEvent) async {
        guard !closed, !silenced else { return }
        sink.yield(event)
        record(event)
        await pace(text: false)
    }

    private func record(_ event: ChatEvent) {
        history.append(event)
        if let sessionId { world.sessions[sessionId] = history }
    }

    /// One main run-loop pass, or a `rate` tick for text.
    private func pace(text: Bool) async {
        if text, let rate {
            try? await Task.sleep(for: .milliseconds(Int(1000 / rate)))
            return
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { done.resume() }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    // MARK: - Waiting for Kore

    /// The first call Kore makes that `wanted` names (or one it made already). A Stop during a
    /// turn ends any wait in it.
    private func waitFor(_ wanted: Call) async -> Call {
        if interrupted { return .interrupt }
        if let i = pending.firstIndex(where: { $0.satisfies(wanted) }) { return pending.remove(at: i) }
        if case .queued = wanted, !queued.isEmpty { return wanted }
        return await withCheckedContinuation { waiter = (wanted, $0) }
    }

    /// Hands a call to the wait that wants it; a call nothing waits for is kept for a later
    /// wait. A Stop wakes any wait (and is never kept: it only ends the turn it came in).
    /// Queued sends are kept in `queued` instead.
    @discardableResult
    private func offer(_ call: Call) -> Bool {
        if let waiter, call == .interrupt || call.satisfies(waiter.call) {
            self.waiter = nil
            waiter.resume.resume(returning: call)
            return true
        }
        if call == .interrupt { return false }
        if case .queued = call { return false }
        pending.append(call)
        return false
    }
}

package enum ScriptedError: LocalizedError {
    case noSuchMessage(String)
    case ambiguous(String)
    case noUsage

    package var errorDescription: String? {
        switch self {
        case .noSuchMessage(let message): "the scripted session has no message \(message)"
        case .ambiguous(let text): "the scripted session has more than one message \(text)"
        case .noUsage: "the script has no usage to answer with"
        }
    }
}

/// Ids for turns, blocks and tools the script doesn't name.
enum ToolID {
    static func make() -> String { "s-" + UUID().uuidString.prefix(8).lowercased() }
}
