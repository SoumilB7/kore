import AgentTools
import Foundation
import KoreCore

@MainActor
package final class ClaudeBackend: ChatBackend {
    package let events: AsyncStream<ChatEvent>
    private let sink: AsyncStream<ChatEvent>.Continuation
    private var options: BackendOptions
    private let translator: ClaudeTranslator
    private var session: ClaudeSession?
    private var backstop = CompactionBackstop()
    private var starting: Task<Void, any Error>?
    private var opening: Task<ClaudeSession, any Error>?
    private var accountClosing: Task<Bool, Never>?
    private var accountBlocked = false
    private var pendingShutdown: PendingCLIShutdown?
    private var observed: Set<String> = []
    private var pump: Task<Void, Never>?
    private var replayPending: Bool
    private var titled: Bool
    private var resolvedTurns: Set<String> = []
    private var tails: [String: Task<Void, Never>] = [:]
    private var alone: Set<String> = []
    private var notices: Task<Void, Never>?
    private var noticesFrom: UInt64 = 0
    private var agentTranscripts: [String: URL] = [:]
    private var earlierFrom: String?
    private var forkNamed = false
    private var transcript: (id: String, reader: ClaudeTranscript)?

    package var sessionId: String? { translator.sessionId }

    private var source: String? { sessionId ?? options.fork?.from }
    // --resume-session-at leaves the file unchanged and history reads from its newest line; remember the cut.
    private var rollbackAt: String?

    private func forgetRollbackPoint() {
        rollbackAt = nil
        if let sessionId { RollbackPoints.forget(sessionId) }
    }

    private static func writesSession(_ event: ClaudeEvent) -> Bool {
        switch event {
        case .assistant, .user: true
        case .raw(let json): json["type"]?.string == "system" && json["subtype"]?.string == "compact_boundary"
        default: false
        }
    }

    private func page(_ id: String, before: String? = nil, userTurns: Int? = nil) async -> ClaudeHistory.Page {
        let reader = reader(id)
        let before = before ?? rollbackAt
        return shown(await Task.detached(priority: .userInitiated) { reader.page(before: before, userTurns: userTurns) }.value)
    }

    private func shown(_ page: ClaudeHistory.Page) -> ClaudeHistory.Page {
        guard !options.hiddenRows.isEmpty else { return page }
        let hidden = options.hiddenRows
        return ClaudeHistory.Page(messages: page.messages.filter { !hidden.contains($0["uuid"]?.string ?? "") }, earlier: page.earlier)
    }

    private func reader(_ id: String) -> ClaudeTranscript {
        if let transcript, transcript.id == id { return transcript.reader }
        let reader = ClaudeTranscript(sessionId: id, in: options.folder)
        transcript = (id, reader)
        return reader
    }

    private func firstPage(_ id: String, before: String?) async -> (page: ClaudeHistory.Page, latest: ClaudeTranscript.Latest?) {
        let reader = reader(id)
        if before == nil, let latest = await Task.detached(priority: .userInitiated, operation: { reader.latest() }).value {
            return (shown(latest.page), latest)
        }
        return (await page(id, before: before), nil)
    }

    private var launches = 0
    private var relaunchReason: String?
    private let log = SessionLog.shared
    private var planAccount: String?

    package init(_ options: BackendOptions, translator: ClaudeTranslator? = nil) {
        self.options = options
        (events, sink) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        self.translator = translator ?? ClaudeTranslator(folder: options.folder, sessionId: options.fork == nil ? options.resume?.id : nil)
        replayPending = options.resume != nil
        titled = options.resume != nil
        if options.fork == nil { rollbackAt = options.resume.flatMap { RollbackPoints.at($0.id) } }
    }

    package func start() async throws {
        if let accountClosing, !(await accountClosing.value) { throw ClaudeSession.Failure.notRunning }
        guard !accountBlocked else { throw ClaudeSession.Failure.notRunning }
        if session != nil { return }
        if let starting { return try await starting.value }
        let task = Task { try await launch() }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    private func launch() async throws {
        try Task.checkCancellation()
        translator.launching()
        backstop.launched()
        options.mode = ProviderDescriptor.claude.held(options.mode, under: options.modeCeiling, most: options.modeMost)
        let folder = options.folder
        let fork = sessionId == nil ? options.fork : nil
        let past: Task<(page: ClaudeHistory.Page, latest: ClaudeTranscript.Latest?), Never>? =
            if !replayPending {
                nil
            } else if let history = fork?.history {
                Task { (page: history, latest: ClaudeTranscript.Latest?.none) }
            } else {
                source.map { id in Task { await firstPage(id, before: fork?.at ?? rollbackAt) } }
            }
        options.fork?.history = nil
        var launch = ClaudeSession.Options(
            cwd: options.folder, model: options.model, effort: options.effort,
            permissionMode: ClaudeSession.PermissionMode(rawValue: options.mode) ?? .default,
            fastMode: options.fastMode ?? false, resume: fork?.from ?? sessionId)
        launch.switchModelsOnFlag = RefusalFallback.saved
        launch.allowBypass = !options.bypassRefusedAsRoot
        launch.askHook = Self.askHook(for: options.mode, pass: stops.openPass, guardFiles: options.guardFiles, agentRules: agentRulesFolder)
        hookOn = launch.askHook
        if let environment = options.environment { launch.environment.merge(try environment()) { $1 } }
        launch.environment.merge(options.guardVariables) { $1 }
        launch.extraArgs += Self.trustArguments(restricted: options.restricted?() ?? false)
        if let fork {
            launch.extraArgs += ["--fork-session", "--resume-session-at", fork.at]
            if let id = fork.id, UUID(uuidString: id) != nil { launch.extraArgs += ["--session-id", id] }
        } else if let rollbackAt {
            launch.extraArgs += ["--resume-session-at", rollbackAt]
        }
        if let pass = options.agentPass {
            let server = options.agentServer ?? KoreReach.mac
            launch.environment.merge(KoreReach.variables(pass: pass, server: server)) { $1 }
            launch.pathFirst = server.pathFolder
            var imported: String?
            if let file = options.instructions { imported = await Task.detached { HandoffWriters.instructionText(file) }.value }
            launch.extraArgs += KoreReach.claudeLaunchArguments(instructions: imported, server: server)
        } else if let instructions = options.instructions {
            launch.extraArgs += ["--append-system-prompt-file", instructions.path]
        }
        // Wait for the previous Kore's CLI to exit before resuming: two processes on one session corrupt it.
        let resumed = sessionId
        let starting = Task { [log] in
            if let resumed { log.waitedOut("claude", chat: resumed, try await LastKore.shared.value.gone()) }
            return try await ClaudeSession.start(launch)
        }
        opening = starting
        launches += 1
        let kind = launches > 1 ? "again" : fork != nil ? "fork" : sessionId != nil ? "resume" : "new"
        var pastMode: String?
        if let past {
            replayPending = false
            let began = ContinuousClock.now
            log.replayStart("claude", chat: source, read: fork?.history != nil ? "fork" : "file")
            let (first, latest) = await past.value
            earlierFrom = first.earlier
            let replayed = await ClaudeTranslator.replayed(first.messages, folder: folder, sessionId: translator.sessionId)
            var carried = replayed.carried
            yield(.replayed(replayed.events + hold(&carried.mode)))
            let shown = Self.ms(ContinuousClock.now - began)
            var corrected = false
            var confirming: Task<(earlier: String?, page: ClaudeHistory.Page?), Never>?
            if let latest, let reader = transcript?.reader {
                confirming = Task.detached(priority: .userInitiated) { reader.confirm(latest) }
            }
            var lookup = await lookUpUnfinished(carried)
            if let confirming {
                let confirmed = await confirming.value
                earlierFrom = confirmed.earlier
                if let exact = confirmed.page.map({ self.shown($0) }) {
                    corrected = true
                    let again = await ClaudeTranslator.replayed(exact.messages, folder: folder, sessionId: translator.sessionId)
                    carried = again.carried
                    yield(.historyReplaced(again.events + hold(&carried.mode)))
                    lookup = await lookUpUnfinished(carried)
                }
            }
            translator.adopt(carried)
            pastMode = carried.mode
            if let transcript, transcript.id == sessionId {
                noticesFrom = transcript.reader.length
            } else if let session = sessionId {
                noticesFrom = ClaudeHistory.size(of: ClaudeHistory.transcript(sessionId: session, in: folder))
            }
            yield(.earlierHistory(earlierFrom != nil))
            log.replayEnd(
                "claude", chat: source, read: latest == nil ? "whole" : "tail", lines: first.messages.count,
                bytes: latest.map { $0.end - $0.from } ?? transcript.map { $0.reader.length },
                ms: Self.ms(ContinuousClock.now - began), shown: shown, corrected: corrected)
            let running = settleUnfinished(lookup)
            translator.take().events.forEach(yield)
            for (id, ran) in running {
                if let ran { yield(.agentProgress(id: id, AgentProgress(duration: .seconds(ran)))) }
                yield(.agentResumed(id: id))
                alone.insert(id)
                observed.insert(id)
                tail(id)
            }
        }
        let session: ClaudeSession
        do {
            session = try await starting.value
        } catch {
            if let pending = error as? PendingCLIShutdown {
                pendingShutdown = pending
                accountBlocked = true
            }
            log.startFailed("claude", chat: sessionId ?? fork?.from, launch: kind, error: error)
            throw error
        }
        let pid = await session.processId
        log.started("claude", chat: sessionId ?? fork?.from, pid: pid, launch: kind)
        peerAddress = pid.map { "uds:/tmp/cc-socks/\($0).sock" }
        planAccount = PlanSnapshot.account(email: await session.capabilities["account"]?["email"]?.string)
        KoreSessions.shared.record(cli: "claude", session: sessionId, folder: options.folder, launch: kind, account: planAccount)
        relaunchReason = nil
        if Task.isCancelled {
            if !(await session.close(waiting: .seconds(6))) { accountBlocked = true }
            throw CancellationError()
        }
        self.session = session
        options.started?()
        opening = nil
        if let mode = pastMode, mode != options.mode, let permission = ClaudeSession.PermissionMode(rawValue: mode) {
            do {
                try await session.setPermissionMode(permission)
                options.mode = mode
                await syncAskHook(mode)
            } catch {}
        }
        pump = Task {
            for await event in session.events { self.handle(await Self.locatingEdit(event)) }
        }
        yield(.controlsLoaded(await controls(session)))
        if let fast = await session.fastMode { yield(.fastModeChanged(Self.report(fast))) }
        let remoteOffered = await session.capabilities["remote_control_available"]?.bool
        yield(.remoteControlUnavailable(remoteOffered == false ? Self.remoteUnavailable : nil))
        if remoteWanted, remoteOffered != false { linkRemote(session) }
        refreshContext()
    }

    private func hold(_ mode: inout String?) -> [ChatEvent] {
        guard let ended = mode, ProviderDescriptor.claude.held(ended, under: options.modeCeiling, most: options.modeMost) != ended else { return [] }
        let held = options.mode
        mode = held
        return [.modeChanged(ModeChange(mode: held, previous: ended, source: .session, at: .now))]
    }

    package func setModeCeiling(_ level: Int?) { options.modeCeiling = level }
    package func setModeMost(_ id: String?) { options.modeMost = id }

    package func setFileGuard(_ on: Bool) async {
        guard options.guardFiles != on else { return }
        options.guardFiles = on
        await syncAskHook(options.mode)
    }

    package func usage() async throws -> PlanReading {
        if let session, let reading = try? await PlanUsage.claude(session) { return reading }
        return try await PlanUsage.claude()
    }

    package func koreShares(for reading: PlanReading) async -> KoreShares? {
        await Task.detached(priority: .utility) { await KoreUsage.shared.shares(for: reading, cli: "claude") }.value
    }

    package nonisolated static func options(_ list: [JSONValue]) -> [ModelOption] {
        list.compactMap { json -> ModelOption? in
            guard let value = json["value"]?.string, value != "default" else { return nil }
            let resolved = json["resolvedModel"]?.string ?? value
            return ModelOption(
                id: value, name: Self.versioned(json["displayName"]?.string ?? value, resolved: resolved),
                resolved: resolved,
                efforts: json["supportedEffortLevels"]?.array?.compactMap(\.string) ?? [],
                supportsAutoMode: json["supportsAutoMode"]?.bool ?? false, supportsFastMode: json["supportsFastMode"]?.bool ?? false)
        }
    }

    package func listModels() async -> [ModelOption]? {
        guard let session, let list = try? await session.listModels() else { return nil }
        return Self.withLongContext(Self.options(list), applied: nil)
    }

    private func controls(_ session: ClaudeSession) async -> ChatControls {
        let listed = Self.options(await session.capabilities["models"]?.array ?? [])
        let applied = try? await session.settings()["applied"]
        let models = Self.withLongContext(listed, applied: applied?["model"]?.string)
        var controls = ChatControls(models: models, model: nil, effort: nil, commands: Self.commands(await session.capabilities["commands"]?.array ?? []))
        if let applied {
            if let model = applied["model"]?.string {
                controls.model = models.first { $0.resolved == model }?.id ?? model
            }
            controls.effort = applied["effort"]?.string
        }
        return controls
    }

    package nonisolated static func commands(_ list: [JSONValue]) -> [SlashCommand] {
        SlashCommand.withRename(list.compactMap { json -> SlashCommand? in
            guard let name = json["name"]?.string, !hidden(name, description: json["description"]?.string ?? "") else { return nil }
            return SlashCommand(
                name: name, description: json["description"]?.string ?? "",
                hint: json["argumentHint"]?.string ?? "", kind: .command)
        })
    }

    nonisolated static let hiddenNames: Set<String> = ["focus", "color", "heapdump", "workflow-launch-exec"]

    package nonisolated static func hidden(_ name: String, description: String) -> Bool {
        hiddenNames.contains(name) || name.hasPrefix("__") || description.localizedCaseInsensitiveContains("(removed)")
    }

    package nonisolated static func versioned(_ name: String, resolved: String) -> String {
        guard ModelFamily.split(name).version == nil else { return name }
        var parts = resolved.replacingOccurrences(of: "[1m]", with: "").split(separator: "-").map(String.init)
        guard parts.first == "claude" else { return name }
        parts.removeFirst()
        if let last = parts.last, last.count == 8, last.allSatisfy(\.isNumber) { parts.removeLast() }
        let numbers = parts.reversed().prefix { $0.count <= 2 && $0.allSatisfy(\.isNumber) }.reversed()
        let family = parts.dropLast(numbers.count).joined(separator: " ")
        guard !numbers.isEmpty, family.caseInsensitiveCompare(name) == .orderedSame else { return name }
        return name + " " + numbers.joined(separator: ".")
    }

    // The CLI lists no 1M-context models though it accepts their `[1m]` ids.
    nonisolated static func withLongContext(_ models: [ModelOption], applied: String?) -> [ModelOption] {
        let suffix = "[1m]"
        var bases: Set<String> = ["opus", "sonnet"]
        if let applied, applied.hasSuffix(suffix), let base = models.first(where: { $0.resolved + suffix == applied }) { bases.insert(base.id) }
        return models.flatMap { model -> [ModelOption] in
            guard bases.contains(model.id), !model.id.hasSuffix(suffix) else { return [model] }
            let long = ModelOption(
                id: model.id + suffix, name: model.name + " · 1M", resolved: model.resolved + suffix, efforts: model.efforts,
                supportsAutoMode: model.supportsAutoMode, supportsFastMode: model.supportsFastMode)
            return [model, long]
        }
    }

    private var remoteWanted = false
    private var remoteSession: String?
    static let remotePlace = "claude.ai/code"
    package static let remoteUnavailable = "Not available for this login"
    static let remotePaused = "paused until the chat runs again"

    package func setRemoteControl(_ on: Bool) async throws {
        if on { try await start() }
        guard let session else {
            remoteWanted = false
            translator.remoteActive = false
            yield(.remoteControl(nil))
            return
        }
        if on {
            remoteWanted = true
            translator.remoteActive = true
            yield(.remoteControl(RemoteControl(state: .connecting, place: Self.remotePlace)))
            do {
                remember(try await session.setRemoteControl(true, reattach: remoteSession))
            } catch {
                remoteWanted = false
                translator.remoteActive = false
                yield(.remoteControl(nil))
                throw error
            }
        } else {
            try await session.setRemoteControl(false)
            remoteWanted = false
            translator.remoteActive = false
            remoteSession = nil
            yield(.remoteControl(nil))
        }
        log.remote("claude", chat: sessionId, on: on)
    }

    package func endRemoteForAccountChange() {
        guard remoteWanted else { return }
        remoteWanted = false
        remoteSession = nil
        translator.remoteActive = false
        yield(.remoteControl(nil))
        yield(.notice(remoteEndedForAccount))
        log.remote("claude", chat: sessionId, on: false)
        if let session { Task { _ = try? await session.setRemoteControl(false) } }
    }

    private func linkRemote(_ session: ClaudeSession) {
        translator.remoteActive = true
        yield(.remoteControl(RemoteControl(state: .connecting, place: Self.remotePlace)))
        Task {
            do {
                remember(try await session.setRemoteControl(true, reattach: remoteSession))
            } catch {
                remoteWanted = false
                translator.remoteActive = false
                yield(.remoteControl(RemoteControl(state: .failed("\(error)"), place: Self.remotePlace)))
            }
        }
    }

    private func remember(_ answer: JSONValue) {
        if let id = answer["bridge_session_id"]?.string { remoteSession = id }
    }

    private func bridge(_ state: String, _ detail: String?) {
        guard remoteWanted else { return }
        switch state {
        case "ready", "connected":
            yield(.remoteControl(RemoteControl(state: .connected, place: Self.remotePlace)))
        case "failed":
            yield(.remoteControl(RemoteControl(state: .failed(detail ?? "the link failed"), place: Self.remotePlace)))
        case "policy_disabled":
            remoteWanted = false
            translator.remoteActive = false
            yield(.remoteControl(nil))
            yield(.remoteControlUnavailable(detail ?? Self.remoteUnavailable))
        default:
            yield(.remoteControl(RemoteControl(state: .connecting, place: Self.remotePlace)))
        }
    }

    private var stderrTail = StderrTail()

    package static var askHook: String? = KoreReach.helper.map { quoted($0.path) + " hook pretool" }

    nonisolated package static func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    package let stops = ClaudeAutoStops()

    private func watchCalls(_ event: ClaudeEvent) {
        switch event {
        case .assistant(_, let blocks, let parent, _) where parent == nil:
            for case .toolUse(let id, let name, let input) in blocks { stops.called(id, tool: name, input: input) }
        case .user(let blocks, let parent, _) where parent == nil:
            for case .toolResult(let id, let content, let isError) in blocks {
                stops.result(id, isError: isError, text: ClaudeTranslator.text(of: content))
            }
        case .raw(let json) where json["type"]?.string == "system" && json["subtype"]?.string == "permission_denied":
            if json["agent_id"]?.string == nil, let id = json["tool_use_id"]?.string { stops.denied(id) }
        case .turnCompleted:
            let shown = stops.card?.id
            guard let card = stops.turnEnded(cwd: options.folder.path, auto: options.mode == "auto") else { return }
            if let shown, shown != card.id { yield(.approvalWithdrawn(shown)) }
            yield(.approvalRequested(card.approval))
        case .exited:
            if let id = stops.dismiss() { yield(.approvalWithdrawn(id)) }
            stops.exited()
        default: break
        }
    }

    // The CLI reloads settings files on its own schedule, so the retry also needs a one-time pass.
    private func answerStop(_ id: String, _ decision: Decision) async {
        switch decision {
        case .allow:
            _ = stops.runOnce(id)
        case .allowAlways:
            if let card = stops.card, card.id == id, let rule = card.rule {
                do { try KoreAlwaysRule.keep(rule, project: options.folder.path) } catch {
                    yield(.notice("Couldn't keep `\(KoreAlwaysRule.shown(rule))` in .claude/settings.local.json: \(error.localizedDescription)"))
                }
            }
            _ = stops.runOnce(id)
        default:
            _ = stops.dismiss()
        }
        await syncAskHook(options.mode)
    }

    private let holds = ClaudePeerHolds()
    package private(set) var peerAddress: String?

    private func held(_ actions: [ClaudePeerHolds.Action]) {
        for action in actions {
            switch action {
            case .policy(let value):
                let session = session
                Task { try? await session?.setCrossSessionInbound(value) }
            case .notice(let text):
                yield(.notice(text))
            case .card(let card):
                yield(.approvalWithdrawn(ClaudePeerHolds.cardID))
                guard let card else { continue }
                var approval = Approval(id: ClaudePeerHolds.cardID, title: card.title, detail: nil, body: nil, canAlwaysAllow: false, questions: [])
                approval.held = card.senders
                approval.allowNote = card.allowNote
                approval.tool = "PeerMessage"
                yield(.approvalRequested(approval))
            }
        }
    }

    package func answerHeld(allow: Bool, by: String?) async {
        holds.bypass = options.mode == "bypassPermissions"
        let actions = holds.answer(allow: allow, by: by)
        held(actions)
        guard holds.open else { return }
        try? await Task.sleep(for: .seconds(ClaudePeerHolds.cap))
        held(holds.tick())
    }

    private func quietRead() async {
        guard let session, let usage = try? await session.usage(), let snapshot = PlanSnapshot.claude(usage: usage, account: planAccount) else { return }
        PlanSnapshotLog.shared.append(snapshot)
        options.planWindows?(snapshot)
    }

    private static func locatingEdit(_ event: ClaudeEvent) async -> ClaudeEvent {
        guard case .permissionRequest(var request) = event, request.toolName == "Edit" else { return event }
        let input = request.input
        request.editLine = await FileBytes.off { PermissionRequest.editLine(input) }
        return .permissionRequest(request)
    }

    private func handle(_ event: ClaudeEvent) {
        if rollbackAt != nil, Self.writesSession(event) { forgetRollbackPoint() }
        if case .permissionRequest(let r) = event, stops.spend(r) {
            let session = session
            Task {
                try? await session?.respond(to: r, .allow)
                await syncAskHook(options.mode)
            }
            return
        }
        switch event {
        case .sessionStarted(let info):
            KoreSessions.shared.record(cli: "claude", session: info.sessionId, folder: options.folder, launch: "started", account: planAccount)
            if let mode = info.permissionMode, case let held = ProviderDescriptor.claude.held(mode, under: options.modeCeiling, most: options.modeMost), held != mode {
                Task { try? await setMode(held) }
            }
        case .raw(let json) where json["type"]?.string == "rate_limit_event":
            var snapshot = PlanSnapshot.claude(rateLimitEvent: json, account: planAccount)
            snapshot?.chat = sessionId
            PlanSnapshotLog.shared.append(snapshot)
            options.planWindows?(snapshot)
            PlanQuietReads.shared.busy("claude", account: planAccount)
        case .turnCompleted:
            watchCalls(event)
            KoreUsageRefresh.soon("claude")
            PlanQuietReads.shared.ended("claude", account: planAccount) { [weak self] in await self?.quietRead() }
        case .stderr(let text):
            stderrTail.append(text)
        case .conversationReset(let id, _):
            if rollbackAt != nil { forgetRollbackPoint() }
            KoreSessions.shared.record(cli: "claude", session: id, folder: options.folder, launch: "cleared", account: planAccount)
        case .bridgeState(let state, let detail):
            bridge(state, detail)
        case .permissionModeChanged(let mode):
            Task { await syncAskHook(mode) }
        case .peerHold(let hold):
            holds.bypass = options.mode == "bypassPermissions"
            held(holds.frame(hold))
        case .assistant, .user:
            watchCalls(event)
        case .raw(let json) where json["subtype"]?.string == "permission_denied":
            watchCalls(event)
        case .exited:
            held(holds.exited())
            watchCalls(event)
        default: break
        }
        translator.translate(event)
        flush()
        if case .turnCompleted(let result) = event, let fast = result.fastMode { yield(.fastModeChanged(Self.report(fast))) }
        if case .sessionStarted(let info) = event, let fast = ClaudeFastMode(info.raw) { yield(.fastModeChanged(Self.report(fast))) }
        if case .exited(let status) = event {
            if remoteWanted { yield(.remoteControl(RemoteControl(state: .failed(Self.remotePaused), place: Self.remotePlace))) }
            if let ended = session { logExit(ended, reported: status) }
            session = nil
            pump = nil
            Task { await endOwnAgents() }
        }
    }

    private func logExit(_ session: ClaudeSession, reported: Int32? = nil) {
        let chat = sessionId
        let log = log
        let stderr = stderrTail.take()
        Task.detached(priority: .utility) {
            let pid = await session.processId
            var end = await session.processEnd
            for _ in 0..<40 where end == nil {
                try? await Task.sleep(for: .milliseconds(200))
                end = await session.processEnd
            }
            log.exited("claude", chat: chat, pid: pid, end: end, reported: reported ?? -1, asked: await session.closeAsked, stderr: stderr)
        }
    }

    package static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private func flush() {
        let (events, followups) = translator.take()
        for event in events {
            yield(event)
            if case .agentSpawned(let agent) = event, agent.background { tail(agent.id) }
            if case .agentResumed(let id) = event {
                alone.remove(id)
                observed.remove(id)
                tail(id, since: .now.addingTimeInterval(-Self.resumeLead))
            }
            if case .turnFinished(_, .interrupted, _) = event { recheckAgents(via: "turn interrupt") }
            if let change = backstop.take(event) { switchAutoCompact(change) }
        }
        for followup in followups { run(followup) }
    }

    private func switchAutoCompact(_ change: CompactionBackstop.Switch) {
        let session = session
        let chat = sessionId
        log.compaction("claude", chat: chat, change == .on ? "backstop-on" : "backstop-off")
        Task { try? await session?.setAutoCompact(change == .on) }
    }

    private func yield(_ event: ChatEvent) {
        if case .agentSpawned(let agent) = event, let parent = agent.parent.sub, observed.contains(parent) {
            observed.insert(agent.id)
        }
        EventLog.write(event)
        sink.yield(event)
        EventLog.loadAgents(event, from: self)
    }

    private func refreshContext() {
        guard let session else { return }
        Task {
            guard let usage = try? await session.contextUsage() else { return }
            translator.contextReported(usage)
            flush()
        }
    }

    private func run(_ followup: ClaudeTranslator.Followup) {
        let folder = options.folder
        switch followup {
        case .contextUsage:
            refreshContext()
        case .peer(let uuid, let turn):
            guard let session = sessionId else { return }
            Task {
                for _ in 0..<15 {
                    let entry = await Task.detached { ClaudeHistory.entry(uuid: uuid, sessionId: session, in: folder) }.value
                    if let entry {
                        if let peer = PeerMessage(entry: entry) {
                            yield(.turnOrigin(turn, .peer))
                            yield(.peerMessage(from: peer.from, text: peer.text, turn: turn, id: entry["uuid"]?.string ?? uuid))
                        } else if ClaudeTranslator.origin(entry["turnOrigin"]?.string) == .schedule {
                            yield(.turnOrigin(turn, .schedule))
                            translator.cronFired(entry)
                            flush()
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        case .cliTurn(let turn, let started):
            guard let session = sessionId else { return }
            Task {
                for _ in 0..<15 {
                    let entry = await Task.detached { ClaudeHistory.latestCLITurn(sessionId: session, in: folder) }.value
                    if let entry, let uuid = entry["uuid"]?.string, !resolvedTurns.contains(uuid),
                        (ClaudeTranslator.date(entry["timestamp"]) ?? .distantPast) > started.addingTimeInterval(-10),
                        let origin = ClaudeTranslator.origin(entry["turnOrigin"]?.string)
                    {
                        resolvedTurns.insert(uuid)
                        yield(.turnOrigin(turn, origin))
                        if origin == .agentFinished {
                            translator.taskNotification(entry)
                            flush()
                        }
                        if origin == .schedule {
                            translator.cronFired(entry)
                            flush()
                        }
                        if let peer = PeerMessage(entry: entry) {
                            yield(.peerMessage(from: peer.from, text: peer.text, turn: turn, id: uuid))
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        case .changes(let turn, let key, let task):
            Task {
                let changes = await task.value
                if !changes.isEmpty { yield(.turnChanges(turn, changes)) }
                if let key, !changes.isEmpty {
                    Task.detached(priority: .utility) { TurnChangeLog.record(changes, key: key, folder: folder) }
                }
            }
        }
    }

    package func agentHistory(_ id: String) async -> [ChatEvent] {
        guard let session = sessionId else { return [] }
        let folder = options.folder
        let known = agentTranscripts[id]
        let entries = await Task.detached {
            (known ?? ClaudeHistory.subagentFile(toolUseId: id, sessionId: session, in: folder)).map { ClaudeHistory.entries(in: $0).entries }
        }.value
        guard let entries else { return [] }
        return await ClaudeTranslator.agentHistory(entries, agent: id, folder: folder)
    }

    private static let resumeLead: TimeInterval = 2

    private static let noticeWait: TimeInterval = 3

    private func tail(_ id: String, since: Date? = nil) {
        guard tails[id] == nil, let session = sessionId else { return }
        let folder = options.folder
        let known = agentTranscripts[id]
        if alone.contains(id) { watchNotices() }
        tailFiles[id] = known
        tailsSince[id] = .now
        tails[id] = Task {
            var file = known
            var offset: UInt64 = 0
            var markedAt: Date?
            while !Task.isCancelled {
                let finished = translator.isFinished(id)
                if file == nil {
                    file = await Task.detached { ClaudeHistory.subagentFile(toolUseId: id, sessionId: session, in: folder) }.value
                    tailFiles[id] = file
                }
                var grew = false
                if let file {
                    let start = offset
                    var (entries, next) = await Task.detached { ClaudeHistory.entries(in: file, from: start) }.value
                    offset = next
                    grew = next > start
                    if grew, start > 0 || since == nil { tailsWrote.insert(id) }
                    if let since { entries = entries.filter { (ClaudeTranslator.date($0["timestamp"]) ?? since) >= since } }
                    for event in translator.agentEntries(entries, agent: id, skippingPrompt: start == 0 && since == nil, live: true) {
                        yield(event)
                    }
                }
                if finished { break }
                if !grew, let file {
                    let state = await Task.detached { ClaudeHistory.Subagent.read(file) }.value
                    if !alone.contains(id) {
                        if let source = stopSource(id, state) { end(id, .stopped, source: source) }
                    } else {
                        switch state.outcome() {
                        case .running:
                            break
                        case .finished:
                            let marked = markedAt ?? .now
                            markedAt = marked
                            if Date.now.timeIntervalSince(marked) >= Self.noticeWait {
                                let tokens = await Task.detached { ClaudeHistory.Subagent.span(file)?.tokens }.value
                                end(id, .completed, tokens: tokens, source: .fileFinished)
                            }
                        case .stopped:
                            end(id, .stopped, source: Self.source(of: state))
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(700))
            }
            tails[id] = nil
            tailFiles[id] = nil
            tailsSince[id] = nil
            tailsWrote.remove(id)
            alone.remove(id)
        }
    }

    private var tailFiles: [String: URL] = [:]
    private var tailsSince: [String: Date] = [:]
    private var tailsWrote: Set<String> = []

    private func stopSource(_ id: String, _ state: ClaudeHistory.Subagent) -> AgentLog.Source? {
        Self.stopSource(state, wrote: tailsWrote.contains(id), since: tailsSince[id])
    }

    static func stopSource(_ state: ClaudeHistory.Subagent, wrote: Bool, since: Date?) -> AgentLog.Source? {
        guard state.interrupted, wrote, let modified = state.modified,
            modified >= (since ?? .distantPast).addingTimeInterval(-resumeLead)
        else { return nil }
        return state.stoppedByUser ? .fileStoppedByUser : .fileStopMarker
    }

    package static func source(of state: ClaudeHistory.Subagent) -> AgentLog.Source {
        if state.stoppedByUser { return .fileStoppedByUser }
        if state.finished { return .fileFinished }
        if state.interrupted { return .fileStopMarker }
        return .fileStaleness
    }

    // The CLI writes agent stop marks a moment after the turn's result; read the files again shortly after.
    private func recheckAgents(via: String) {
        guard !tails.isEmpty else { return }
        Task {
            for delay in [0, 600, 1500] {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                let files = tailFiles.filter { !translator.isFinished($0.key) && tails[$0.key] != nil }
                guard !files.isEmpty else { return }
                let states = await Task.detached { files.mapValues { ClaudeHistory.Subagent.read($0) } }.value
                for (id, state) in states.sorted(by: { $0.key < $1.key }) where !translator.isFinished(id) {
                    if alone.contains(id) {
                        if state.outcome() == .stopped { end(id, .stopped, source: Self.source(of: state), via: via) }
                    } else if let source = stopSource(id, state) {
                        end(id, .stopped, source: source, via: via)
                    }
                }
            }
        }
    }

    private func end(_ id: String, _ status: AgentStatus, tokens: Int? = nil, source: AgentLog.Source, via: String? = nil) {
        translator.agentEnded(id, status, tokens: tokens, source: source, via: via)
        flush()
    }

    private struct UnfinishedLookup {
        var open: [(id: String, background: Bool)] = []
        var found: [String: ClaudeHistory.Subagent] = [:]
        var spans: [String: ClaudeHistory.Subagent.Span] = [:]
    }

    private func lookUpUnfinished(_ carried: ClaudeTranslator.Carried) async -> UnfinishedLookup {
        let open = carried.spawned.filter { carried.finished[$0] == nil }.map { ($0, carried.background.contains($0)) }
        guard let session = sessionId, !open.isEmpty else { return UnfinishedLookup(open: open) }
        let ids = Set(open.map(\.0))
        let agentIds = carried.agentFiles
        let folder = options.folder
        let (found, spans) = await Task.detached(priority: .userInitiated) {
            let found = ClaudeHistory.subagents(toolUseIds: ids, agentIds: agentIds, sessionId: session, in: folder)
            let spans = found.filter { $0.value.outcome() != .stopped }
                .compactMapValues { ClaudeHistory.Subagent.span($0.transcript) }
            return (found, spans)
        }.value
        return UnfinishedLookup(open: open, found: found, spans: spans)
    }

    private func settleUnfinished(_ lookup: UnfinishedLookup) -> [(id: String, ran: TimeInterval?)] {
        let (open, found, spans) = (lookup.open, lookup.found, lookup.spans)
        guard let session = sessionId, !open.isEmpty else { return [] }
        var running: [(id: String, ran: TimeInterval?)] = []
        let log = translator.log
        for (id, background) in open.sorted(by: { $0.id < $1.id }) {
            guard let agent = found[id] else {
                log.status("claude", chat: session, agent: id, to: "stopped", source: .replay, via: "no files")
                continue
            }
            agentTranscripts[id] = agent.transcript
            switch agent.outcome() {
            case .finished:
                let span = spans[id]
                translator.agentEnded(
                    id, .completed, duration: span.map { .seconds($0.end.timeIntervalSince($0.start)) }, tokens: span?.tokens,
                    source: .fileFinished, via: "replay")
            case .running where background:
                running.append((id, spans[id].map { Date.now.timeIntervalSince($0.start) }))
                log.resumed("claude", chat: session, agent: id, via: "replay, files still written")
            case .running:
                log.status("claude", chat: session, agent: id, to: "stopped", source: .replay, via: "foreground")
            case .stopped:
                log.status("claude", chat: session, agent: id, to: "stopped", source: Self.source(of: agent), via: "replay")
            }
        }
        return running
    }

    private func watchNotices() {
        guard notices == nil, let session = sessionId else { return }
        let file = ClaudeHistory.transcript(sessionId: session, in: options.folder)
        notices = Task {
            while !Task.isCancelled, !alone.isEmpty {
                let start = noticesFrom
                let (texts, next) = await Task.detached { ClaudeHistory.taskNotifications(in: file, from: start) }.value
                noticesFrom = next
                for text in texts { translator.taskNotification(text: text) }
                if !texts.isEmpty { flush() }
                try? await Task.sleep(for: .seconds(1))
            }
            notices = nil
        }
    }

    package func fork(message id: String?, text: String) async throws -> ForkStart {
        guard let source else { return .fresh }
        let (found, target) = try await find(id, text, in: source)
        let messages = found.messages
        guard let before = messages[..<target].lastIndex(where: { !ClaudeHistory.isBoundary($0) }),
            let at = messages[before]["uuid"]?.string
        else { return .fresh }
        let history = ClaudeHistory.Page(messages: Array(messages[...before]), earlier: found.earlier)
        return .pending(ForkPoint(from: source, at: at, history: history))
    }

    private func find(_ id: String?, _ text: String, in source: String) async throws -> (page: ClaudeHistory.Page, at: Int) {
        var found = await page(source, before: id)
        if id != nil, found.messages.isEmpty { found = await page(source) }
        return (found, try Self.message(id, text, in: found.messages))
    }

    package static func message(_ id: String?, _ text: String, in messages: [JSONValue]) throws -> Int {
        if let id, let found = messages.lastIndex(where: { $0["uuid"]?.string == id }) { return found }
        guard !text.isEmpty else { throw ForkError.notFound }
        let matches = messages.indices.filter { ClaudeTranslator.sentText(messages[$0]).map { Self.sent($0, as: text) } ?? false }
        guard let match = matches.first else { throw ForkError.notFound }
        guard matches.count == 1 else { throw ForkError.ambiguous }
        return match
    }

    private static func sent(_ sent: String, as text: String) -> Bool {
        guard sent != text else { return true }
        guard sent.hasPrefix(text + "\n\n") else { return false }
        let notes = sent.dropFirst(text.count + 2)
        return notes.hasPrefix("@") || Attachments.isFileNote(String(notes))
    }

    package func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        let left = try await rollbacks.run { [self] in try await cutBack(message: id, text: text) }
        if let session = sessionId {
            if let id { FileHistory.of(session).cut(message: id) } else { FileHistory.of(session).forgetCut() }
        }
        return left
    }

    package func restorePlan() async -> FileRestorePlan? { await TurnFiles.plan(session: sessionId, folder: options.folder) }
    package func restoreFiles() async -> FileRestorePlan? { await TurnFiles.restore(session: sessionId, folder: options.folder) }

    private let rollbacks = OneAtATime()

    private func cutBack(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        // A CLI still starting would come up holding the whole history: let its launch end before cutting.
        if let starting { _ = try? await starting.value }
        guard let sessionId else { throw ForkError.notSaved }
        let (found, target) = try await find(id, text, in: sessionId)
        let messages = found.messages
        guard let before = messages[..<target].lastIndex(where: { !ClaudeHistory.isBoundary($0) }),
            let at = messages[before]["uuid"]?.string
        else { throw ForkError.notFound }
        rollbackAt = at
        RollbackPoints.set(at, for: sessionId)
        replayPending = false
        await end(reason: "rollback", wholeTree: true)
        if remoteWanted { Task { try? await start() } }
        let replayed = await ClaudeTranslator.replayed(Array(messages[...before]), folder: options.folder, sessionId: sessionId)
        translator.adopt(replayed.carried)
        earlierFrom = found.earlier
        return (replayed.events, found.earlier != nil)
    }

    package func forkAtEnd() async throws -> ForkStart {
        guard let source else { return .fresh }
        let found = await page(source)
        guard let last = found.messages.last(where: { !ClaudeHistory.isBoundary($0) }), let at = last["uuid"]?.string else {
            return .fresh
        }
        return .pending(ForkPoint(from: source, at: at, history: found))
    }

    package func earlier() async -> (events: [ChatEvent], more: Bool)? { await earlier(turns: 10) }

    package func earlierMessages() async -> [EarlierMessage] {
        guard let from = earlierFrom, let source else { return [] }
        return await earlierMessages(before: from, in: source)
    }

    package func unloadPoint(message id: String?, text: String) async -> UnloadPoint? {
        guard let id, let sessionId, options.hiddenRows.isEmpty else { return nil }
        let found = await page(sessionId, before: id, userTurns: 1)
        guard found.messages.first?["uuid"]?.string == id, let earlier = found.earlier else { return nil }
        return UnloadPoint(earlier: earlier, messages: await earlierMessages(before: earlier, in: sessionId))
    }

    package func unloaded(to earlier: String) { earlierFrom = earlier }

    private func earlierMessages(before from: String, in source: String) async -> [EarlierMessage] {
        let reader = reader(source)
        let said = await Task.detached(priority: .userInitiated) { reader.prompts(before: from) }.value
        var turns = 0
        var messages: [EarlierMessage] = []
        for message in said.reversed() {
            if message.startsTurn { turns += 1 }
            if message.summary { continue }
            messages.append(EarlierMessage(text: message.text, turns: max(turns + (message.startsTurn ? 0 : 1), 1)))
        }
        return messages.reversed()
    }

    package func history(before cursor: String?, turns: Int) async -> HistoryPage? {
        guard let from = cursor ?? earlierFrom, let source else { return nil }
        let older = await page(source, before: from, userTurns: turns)
        let replayed = await ClaudeTranslator.replayed(older.messages, folder: options.folder, sessionId: source)
        return HistoryPage(events: replayed.events, earlier: older.earlier)
    }

    package func earlier(turns: Int) async -> (events: [ChatEvent], more: Bool)? {
        guard let from = earlierFrom, let source else { return nil }
        let older = await page(source, before: from, userTurns: turns)
        earlierFrom = older.earlier
        let replayed = await ClaudeTranslator.replayed(older.messages, folder: options.folder, sessionId: source)
        translator.adopt(replayed.carried, history: true)
        return (replayed.events, older.earlier != nil)
    }

    package func compact(instructions: String) async throws {
        try await start()
        guard let session else { return }
        translator.compactSent()
        do {
            try await session.send(instructions.isEmpty ? "/compact" : "/compact \(instructions)", uuid: translator.ownSend())
        } catch {
            translator.compactSent(false)
            throw error
        }
    }

    package func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        try await start()
        guard let session else { return false }
        if let card = stops.dismiss() { yield(.approvalWithdrawn(card)) }
        await syncAskHook(options.mode)
        if text.trimmingCharacters(in: .whitespaces) == "/compact" { translator.compactRequested = true }
        let midTurn = queued != nil && translator.turn != nil
        let uuid = midTurn ? queued : translator.ownSend(id ?? UUID().uuidString.lowercased())
        if let queued, midTurn {
            translator.pendingQueued.insert(queued)
        } else if let queued {
            translator.startQueuedTurn(queued)
        } else {
            translator.openTurn(.user)
        }
        if !midTurn, let uuid { translator.files.mark(message: uuid) }
        flush()
        await translator.files.ready()
        let note = turnNote.map(Self.noteBlock)
        turnNote = nil
        do {
            if let note, files.isEmpty {
                try await session.send(content: [note, ["type": "text", "text": .string(text)]], uuid: uuid)
            } else if files.isEmpty {
                try await session.send(text, uuid: uuid)
            } else {
                let folder = options.folder
                let content = await Task.detached {
                    Attachments.claudeContent(text: text, files: files, folder: folder, media: await AttachedMedia.read(files))
                }.value
                try await session.send(content: note.map { JSONValue.array([$0] + (content.array ?? [content])) } ?? content, uuid: uuid)
            }
        } catch {
            if let queued, midTurn {
                translator.pendingQueued.remove(queued)
            } else {
                translator.abandonTurn()
            }
            flush()
            throw error
        }
        if let title = options.forkTitle, !forkNamed {
            forkNamed = true
            translator.askedTitles.append(title)
            try? await session.rename(title)
        }
        if !titled && !text.isEmpty && !text.hasPrefix("/") {
            titled = true
            Task { if let title = try? await session.generateTitle(from: text) { yield(.titleChanged(title)) } }
        }
        return true
    }

    private var turnNote: String?

    package static func noteBlock(_ note: String) -> JSONValue {
        .object(["type": "text", "text": .string(note.hasSuffix("\n") ? note : note + "\n\n")])
    }

    package func noteNextTurn(_ note: String) { turnNote = note }

    package func interrupt() async {
        translator.interruptRequested()
        try? await session?.interrupt(cancelQueued: !translator.pendingQueued.isEmpty)
        recheckAgents(via: "stop")
    }

    package func respond(to approvalID: String, _ decision: Decision) async {
        if approvalID.hasPrefix(ClaudeAutoStops.idPrefix) { return await answerStop(approvalID, decision) }
        if approvalID == ClaudePeerHolds.cardID {
            if case .deny = decision { return await answerHeld(allow: false, by: nil) }
            return await answerHeld(allow: true, by: nil)
        }
        guard let request = translator.request(approvalID), let session else { return }
        try? await session.respond(to: request, Self.decision(decision, for: request, in: options.folder))
    }

    package static func decision(_ decision: Decision, for request: PermissionRequest, in folder: URL) -> PermissionDecision {
        switch decision {
        case .allow: .allow
        case .allowAlways where request.personOnly || railed(request, in: folder):
            ClaudeTranslator.alwaysRule(request, in: folder).map { .allowRule($0) } ?? .allow
        case .allowAlways: .allowAlways
        case .deny: .deny(message: ClaudeTranslator.deniedCall)
        case .answers(let answers): .answers(answers.mapValues { $0.joined(separator: ", ") })
        case .approvePlan(let autoAcceptEdits): autoAcceptEdits ? .allowSettingMode("acceptEdits") : .allow
        case .keepPlanning: .deny(message: "The user wants to keep planning. Ask what to change.")
        }
    }

    static func railed(_ request: PermissionRequest, in folder: URL) -> Bool {
        guard request.toolName == "Bash", let command = request.input["command"]?.string else { return false }
        return PlanAllowRails.railed(command, cwd: folder.path)
    }

    package func setMode(_ id: String) async throws {
        if id == ClaudeModes.fullAccess, options.bypassRefusedAsRoot { throw FullAccessRefused(description: Self.fullAccessAsRoot) }
        options.mode = id
        if id == ClaudeModes.fullAccess, let starting { _ = try? await starting.value }
        guard let session, let mode = ClaudeSession.PermissionMode(rawValue: id) else { return }
        translator.requestMode(id)
        do {
            try await session.setPermissionMode(mode)
        } catch {
            translator.modeRefused()
            flush()
            throw error
        }
        await syncAskHook(id)
    }

    package nonisolated static let fullAccessAsRoot = "Full access isn't available here: Claude refuses it when running as root."

    package struct FullAccessRefused: Error, CustomStringConvertible {
        package let description: String
        package init(description: String) { self.description = description }
    }

    static func trustArguments(restricted: Bool) -> [String] { restricted ? ["--setting-sources", "user"] : [] }

    package static func askHook(for mode: String, pass: KoreAskList.Pass?, guardFiles: Bool = false, agentRules: String? = nil) -> String? {
        guard let askHook else { return nil }
        let once = mode == "auto" ? pass : nil
        guard once != nil || guardFiles || agentRules != nil else { return nil }
        return askHook + (guardFiles ? " " + HelperFileGuard.flag : "") + (once.map { " --once " + $0.argument } ?? "")
            + (agentRules.map { " \(AgentRules.flag) " + AgentRules.argument($0) } ?? "")
    }

    private var agentRulesFolder: String? { AgentRules.has(folder: options.folder.path) ? options.folder.path : nil }

    package func agentRulesChanged() async { await syncAskHook(options.mode) }

    private var hookOn: String?

    private func syncAskHook(_ mode: String) async {
        let want = Self.askHook(for: mode, pass: stops.openPass, guardFiles: options.guardFiles, agentRules: agentRulesFolder)
        guard want != hookOn, let session else { return }
        let was = hookOn
        hookOn = want
        do { try await session.setAskHook(want) } catch { hookOn = was }
    }

    package func setPlanMode(_ on: Bool) async {}

    package func setModel(_ id: String) async throws {
        options.model = id
        try await session?.setModel(id)
        refreshContext()
    }

    package func setEffort(_ level: String) async {
        options.effort = level
        try? await session?.setEffort(level)
    }

    package func setFastMode(_ on: Bool) async throws {
        guard let session else { throw ClaudeSession.Failure.notRunning }
        try await session.setFastMode(on)
        options.fastMode = on
        yield(.fastModeChanged(FastModeReport(on: on, offered: nil)))
    }

    package nonisolated static func report(_ fast: ClaudeFastMode) -> FastModeReport {
        FastModeReport(on: fast.state != .off, paused: fast.state == .cooldown, offered: fast.offered, unavailable: unavailable(fast.blocked))
    }

    nonisolated private static func unavailable(_ reason: String?) -> String? {
        switch reason {
        case nil, "sdk_opt_in_required", "pending": nil
        case "extra_usage_disabled": "Requires usage credits"
        case "free": "Requires a paid account"
        case "preference": "Disabled by your organization"
        case "network_error": "Unavailable while the connection is interrupted"
        case "model_not_allowed": "Model unavailable for fast mode"
        case "not_first_party": "Requires the Anthropic API directly"
        default: "Fast mode is currently unavailable"
        }
    }

    package func rename(_ title: String) async throws {
        if options.forkTitle != nil, !forkNamed {
            options.forkTitle = title
            titled = true
            return
        }
        try await start()
        titled = true
        translator.askedTitles.append(title)
        try await session?.rename(title)
    }

    package func stopAgent(_ id: String) async {
        guard let task = translator.taskId(forAgent: id) else { return }
        try? await session?.stopTask(task)
    }

    package func stopCommand(_ id: String) async throws {
        guard let session else { throw ClaudeSession.Failure.notRunning }
        translator.stopRequested(id)
        do {
            try await session.stopTask(id)
        } catch {
            translator.stopRefused(id)
            guard ClaudeSession.alreadyEnded(error) else { throw error }
            translator.commandGone(id)
            flush()
        }
    }

    package func backgroundCommand(_ id: String) async throws {
        guard let session else { throw ClaudeSession.Failure.notRunning }
        guard let call = translator.commands.toolId(of: id) else { return }
        _ = try await session.backgroundTask(toolUseId: call)
    }

    package func commandOutput(_ id: String) async -> String? {
        try? await session?.taskOutput(id)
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
        pump?.cancel()
        pump = nil
        let initializing: ClaudeSession?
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
        if let old { log.relaunch("claude", chat: sessionId, reason: "account changed"); logExit(old) }
        session = nil
        self.opening = nil
        let observed = observed
        let ownedTails = tails.filter { !observed.contains($0.key) }
        for task in ownedTails.values { task.cancel() }
        for task in ownedTails.values { await task.value }
        translator.accountStopped(observed: observed)
        flush()
        accountBlocked = false
        return true
    }

    package func relaunch(reason: String) async {
        await end(reason: reason)
        if remoteWanted { Task { try? await start() } }
    }

    package func rest() async -> Bool {
        guard session != nil, starting == nil, !remoteWanted else { return false }
        await end(reason: "idle")
        return true
    }

    private func end(reason: String, wholeTree: Bool = false) async {
        guard let session else { return }
        log.relaunch("claude", chat: sessionId, reason: reason)
        translator.relaunched()
        flush()
        pump?.cancel()
        pump = nil
        self.session = nil
        if wholeTree { _ = await session.close(waiting: .seconds(6)) } else { await session.close(awaitingExit: .seconds(2)) }
        await endOwnAgents()
        logExit(session)
    }

    private func endOwnAgents() async {
        let owned = tails.filter { !observed.contains($0.key) }
        translator.cliExited(observed: observed)
        flush()
        for tail in owned.values { await tail.value }
        translator.cliExitRead(agents: Set(owned.keys))
        flush()
    }

    package func close() async {
        for tail in tails.values { tail.cancel() }
        tails = [:]
        tailFiles = [:]
        tailsSince = [:]
        tailsWrote = []
        notices?.cancel()
        notices = nil
        pump?.cancel()
        pump = nil
        let session = session
        self.session = nil
        await session?.close()
        if let session { logExit(session) }
        sink.finish()
    }
}
