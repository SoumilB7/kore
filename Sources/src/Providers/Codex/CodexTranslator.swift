import AgentTools
import Foundation
import KoreCore

package final class CodexTranslator {
    package let files: TurnFiles
    private let folder: URL
    package private(set) var threadId: String?
    package var planMode = false
    package private(set) var mode: String?
    private var planKnown = false
    var compactRequested = false
    private var retrying = false
    private var compacting = false
    private var contextUsed: Int?
    private var contextWindow: Int?
    private var reportedContext: ContextUsage?
    private var replaying = false
    private var authRecovering = false

    private var out: [ChatEvent] = []
    private var changeTasks: [(TurnID, Task<[FileChange], Never>)] = []
    private var pending: [String: CodexApproval] = [:]

    private var turn: TurnID?
    private var lastItem: String?
    private var turnUserItems: Set<String> = []
    var pendingSteer: Set<String> = []
    private var queuedInFlight: Set<String> = []
    private var lastEndedTurn: String?
    var nextTurnQueued: String?
    var remoteActive = false
    var ownTurnSent = false
    private var turnHadPrompt = false

    func compactRefused() { compactRequested = false }
    private var remoteTurn = false
    private var phases: [String: String] = [:]
    private var streamedText: Set<String> = []
    private var streamedOutput: Set<String> = []
    private var inTurnOutput: [String: String] = [:]
    private static let inTurnTail = 16_384
    private var itemChanges: [String: [FileChange]] = [:]
    private var turnItems: [TurnItem] = []
    private enum TurnItem { case message(String), tool }
    private var finalMarked = false
    private var replayChanges: [FileChange] = []
    private var recordedChanges: TurnChangeLog.Lookup?

    private var childTurns: [String: String] = [:]
    private var childTools: [String: Int] = [:]
    private var spawned: Set<String> = []
    private var finished: Set<String> = []
    private var parents: [String: AgentID] = [:]
    private var spawnedIn: [String: TurnID] = [:]
    private var background: Set<String> = []
    private var finishedBy: [String: String] = [:]
    private var childRan: Set<String> = []
    private var lastText: [String: String] = [:]
    private var failures: [String: String] = [:]
    private var failedUnsaid: Set<String> = []
    package var agentThreads: [String: CodexAgentThread] = [:]
    private var lookedUp: Set<String> = []
    package var log: AgentLog = .shared
    package private(set) var commands = CodexCommands()

    package init(folder: URL) {
        self.folder = folder
        files = TurnFiles(folder: folder)
    }

    var hasPending: Bool { !out.isEmpty }

    package func take() -> (events: [ChatEvent], changes: [(TurnID, Task<[FileChange], Never>)]) {
        defer {
            out = []
            changeTasks = []
        }
        return (out, changeTasks)
    }

    package func request(_ id: String) -> CodexApproval? { pending.removeValue(forKey: id) }

    func childTurn(_ thread: String) -> String? { childTurns[thread] }

    package func work(of turns: Set<TurnID>) -> (terminals: [(process: String, owner: AgentID)], children: [(thread: String, turn: String)]) {
        let children = childTurns.filter { spawnedIn[$0.key].map(turns.contains) == true }
        return (commands.live(of: turns), children.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
    }

    private static func isTurnWork(_ event: CodexEvent) -> Bool {
        switch event {
        case .itemStarted, .textDelta, .reasoningDelta, .planDelta: true
        default: false
        }
    }

    private func openTurn(_ id: TurnID, at date: Date) {
        turn = id
        lastItem = nil
        turnUserItems.removeAll()
        turnHadPrompt = false
        turnItems = []
        finalMarked = false
        if !replaying {
            remoteTurn = remoteActive && !ownTurnSent
            ownTurnSent = false
        }
        if replaying { replayChanges = [] } else { files.begin() }
        out.append(.turnStarted(id, origin: .user, at: date))
    }

    private func finishTurn(_ id: TurnID, _ outcome: TurnOutcome, duration: Duration?) {
        if case .interrupted = outcome, !replaying { stopForeground() }
        if !finalMarked {
            let lastTool = turnItems.lastIndex { if case .tool = $0 { true } else { false } }
            let after = turnItems[(lastTool.map { $0 + 1 } ?? 0)...]
            if let last = after.last(where: { if case .message = $0 { true } else { false } }),
                case .message(let item) = last
            {
                out.append(.finalAnswer(item))
            }
        }
        out.append(.turnFinished(id, outcome, duration: duration))
        if replaying {
            let changes = recordedChanges?.changes(id) ?? FileChange.mergedByPath(replayChanges)
            if !changes.isEmpty { out.append(.turnChanges(id, changes)) }
        } else {
            changeTasks.append((id, files.finish(key: id, session: threadId)))
        }
        turn = nil
        turnItems = []
    }

    package func translate(_ event: CodexEvent, agent: AgentID = .main) {
        if retrying, agent == .main {
            switch event {
            case .textDelta, .reasoningDelta, .itemStarted, .turnCompleted:
                retrying = false
                out.append(.connection(.ok))
            default: break
            }
        }
        if agent == .main, turn == nil, !replaying, Self.isTurnWork(event) { openTurn(ToolText.newID(), at: .now) }
        switch event {
        case .threadStarted(let id, _, let raw):
            threadId = id
            out.append(.sessionIdentified(id))
            if let name = Self.threadName(raw["thread"]?["name"]) { out.append(.titleAnnounced(name)) }
        case .turnStarted(let id):
            if case .sub(let thread) = agent {
                if !childRan.insert(thread).inserted { resume(thread) }
                childTurns[thread] = id
            } else {
                openTurn(id, at: .now)
            }
        case .textDelta(let item, let text):
            guard !text.isEmpty else { return }
            if agent == .main, !finalMarked, phases[item] == "final_answer" {
                finalMarked = true
                out.append(.finalAnswer(item))
            }
            streamedText.insert(item)
            out.append(.text(item, .answer, text, agent: agent))
        case .reasoningDelta(let item, let text):
            guard !text.isEmpty else { return }
            streamedText.insert(item)
            out.append(.text(item, .thinking, text, agent: agent))
        case .planDelta(let item, let text):
            guard !text.isEmpty else { return }
            streamedText.insert(item)
            out.append(.text(item, .plan, text, agent: agent))
        case .commandOutputDelta(let item, let text) where commands.isRow(item):
            out.append(.commandOutput(id: item, text))
        case .commandOutputDelta(let item, let text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { streamedOutput.insert(item) }
            if !replaying {
                inTurnOutput[item, default: ""].append(text)
                if let kept = inTurnOutput[item], kept.utf8.count > Self.inTurnTail * 2 {
                    inTurnOutput[item] = OutputTail.tail(kept, bytes: Self.inTurnTail)
                }
            }
            out.append(.toolOutput(id: item, text, agent: agent))
        case .itemStarted(let item):
            itemStarted(item, agent: agent)
        case .itemCompleted(let item):
            itemCompleted(item, agent: agent)
        case .approvalRequest(let a):
            pending[a.id.compact] = a
            out.append(.approvalRequested(approval(a)))
        case .approvalResolved(let id):
            pending[id.compact] = nil
            out.append(.approvalWithdrawn(id.compact))
        case .turnCompleted(let result):
            if case .sub(let thread) = agent {
                childTurns[thread] = nil
                if result.status == "failed", let why = result.errorMessage {
                    failures[thread] = Self.cleanError(why)
                    if failedUnsaid.remove(thread) != nil { out.append(.agentFinished(id: thread, .failed, result: failures[thread])) }
                }
                if !replaying { commandsOutlived(agent: agent) }
                if result.status != "interrupted" { outlived(agent) }
                if background.contains(thread) {
                    finish(
                        thread, result.status == "interrupted" ? .stopped : result.status == "failed" ? .failed : .completed,
                        source: .childTurn)
                }
                return
            }
            pending.removeAll()
            lastEndedTurn = result.turnId
            for id in pendingSteer.subtracting(queuedInFlight) { dropQueued(id, via: "turn-ended") }
            var outcome: TurnOutcome =
                switch result.status {
                case "interrupted": .interrupted
                case "failed": .failed(Self.cleanError(result.errorMessage ?? "Turn failed"))
                default: .completed
                }
            if case .failed(let message) = outcome, CodexError.isUnauthorized(result.raw["turn"]?["error"]) || authRecovering {
                outcome = .authFailed(message)
            }
            if case .failed(let message) = outcome, let hit = PlanLimitHit.codex(result.raw["turn"]?["error"]) {
                outcome = .limited(message, resetsAt: hit.resetsAt)
            }
            authRecovering = false
            if compacting {
                let ownTurn = compactRequested
                compacting = false
                compactRequested = false
                if result.status != "completed" {
                    out.append(.compactionFailed(Self.cleanError(result.errorMessage ?? "Compaction \(result.status)")))
                    if !turnHadPrompt, ownTurn || result.status != "interrupted" { outcome = .completed }
                }
            }
            finishTurn(turn ?? result.turnId, outcome, duration: result.durationMs.map { .milliseconds($0) })
            if outcome != .interrupted { outlived(.main) }
            commandsOutlived(agent: .main)
        case .raw(let method, let params):
            if method == "modelProvider/authRecoveryStarted" { authRecovering = true }
            if method == "modelProvider/authRecoveryCompleted" { authRecovering = false }
            if method == "thread/name/updated", agent == .main, let name = Self.threadName(params["threadName"]) {
                out.append(.titleChanged(name, rename: true))
            }
            if method == "turn/diff/updated", agent == .main, let diff = params["diff"]?.string {
                files.setTurnDiff(diff)
            }
            if method == "thread/settings/updated", agent == .main, let settings = CodexTurnSettings(params["threadSettings"] ?? .null) {
                apply(settings, .user, at: .now)
            }
            if method == "thread/tokenUsage/updated", !replaying, let last = params["tokenUsage"]?["last"],
                let total = params["tokenUsage"]?["total"]?["totalTokens"]?.int
            {
                let thread = params["threadId"]?.string ?? agent.sub ?? "main"
                let request = RequestUsage(
                    id: "\(thread)-\(total)", at: .now, model: nil, agent: agent.sub, input: last["inputTokens"]?.int ?? 0,
                    output: last["outputTokens"]?.int ?? 0, cacheRead: last["cachedInputTokens"]?.int ?? 0)
                if request.input + request.output > 0 { out.append(.requestUsage(request)) }
            }
            if method == "thread/tokenUsage/updated", case .sub(let thread) = agent, !replaying,
                let total = params["tokenUsage"]?["total"]?["totalTokens"]?.int
            {
                out.append(.agentProgress(id: thread, AgentProgress(tokens: total)))
            }
            if method == "thread/tokenUsage/updated", agent == .main, let used = params["tokenUsage"]?["last"]?["totalTokens"]?.int {
                contextUsed = used
                contextWindow = params["tokenUsage"]?["modelContextWindow"]?.int ?? contextWindow
                reportContext(used, at: .now)
            }
        case .subThread(let thread, let method, let params):
            let child = CodexEvent(notification: method, params: params)
            if !spawned.contains(thread) { spawn(thread, parent: .main, toolId: nil, name: nil, prompt: nil, model: nil) }
            translate(child, agent: .sub(thread))
        case .exited(let status):
            pending.removeAll()
            for id in pendingSteer {
                SessionLog.shared.queue("dropped", "codex", chat: threadId, id: id, via: "exited")
                out.append(.queuedMessage(id: id, .dropped))
            }
            pendingSteer.removeAll()
            queuedInFlight.removeAll()
            nextTurnQueued = nil
            turn = nil
            commands.endAll(at: .now, into: &out)
            out.append(.exited(status: status))
        case .error(let message, let willRetry) where willRetry && agent == .main:
            retrying = true
            let tries = Self.tries(message)
            out.append(.connection(.retrying(attempt: tries?.attempt, of: tries?.of)))
        case .error, .stderr, .remoteControl:
            break
        }
    }

    package static func tries(_ message: String) -> (attempt: Int, of: Int)? {
        guard let open = message.range(of: "("), let slash = message[open.upperBound...].firstIndex(of: "/"),
            let attempt = Int(message[open.upperBound..<slash])
        else { return nil }
        let rest = message[message.index(after: slash)...].prefix { $0.isNumber }
        return Int(rest).map { (attempt, $0) }
    }

    private func commandsOutlived(agent: AgentID) {
        let before = out.count
        commands.turnCompleted(agent: agent, folder: folder, at: .now, into: &out)
        for event in out[before...] {
            guard case .commandStarted(let command) = event, let printed = inTurnOutput.removeValue(forKey: command.id), !printed.isEmpty
            else { continue }
            out.append(.commandOutput(id: command.id, printed))
        }
    }

    private func itemStarted(_ item: CodexItem, agent: AgentID) {
        if !replaying { commands.started(item, agent: agent, turn: agent.sub.map { spawnedIn[$0] } ?? turn, at: .now) }
        if agent == .main, !replaying {
            if item.type == "userMessage" {
                turnHadPrompt = true
                if remoteActive, remoteMessage(item) { return }
                acknowledgeSteer(item, via: "item-started")
                return
            }
            lastItem = item.id
        }
        if item.type == "contextCompaction", agent == .main, !replaying {
            compacting = true
            out.append(.compactionStarted(auto: !compactRequested))
        }
        if let tool = tool(item) {
            out.append(.toolStarted(tool, agent: agent))
            if agent == .main { turnItems.append(.tool) }
            if case .sub(let thread) = agent, !replaying {
                childTools[thread, default: 0] += 1
                out.append(.agentProgress(id: thread, AgentProgress(tools: childTools[thread], lastTool: tool.name)))
            }
        }
        switch item.type {
        case "agentMessage":
            if let phase = item.raw["phase"]?.string { phases[item.id] = phase }
            if agent == .main { turnItems.append(.message(item.id)) }
        case "fileChange":
            itemChanges[item.id] = FileChange.codex(item.raw["changes"])
        case "subAgentActivity", "collabAgentToolCall":
            agentItem(item, agent: agent)
        default:
            break
        }
    }

    func queuedRequest(_ id: String, startsTurn: Bool = false) {
        pendingSteer.insert(id)
        queuedInFlight.insert(id)
        if startsTurn { nextTurnQueued = id }
    }

    func queuedAccepted(_ id: String, turn: String?) {
        queuedInFlight.remove(id)
        guard pendingSteer.contains(id), let turn, lastEndedTurn == turn else { return }
        dropQueued(id, via: "accepted-after-turn-ended")
    }

    func queuedRejected(_ id: String) {
        pendingSteer.remove(id)
        queuedInFlight.remove(id)
        if nextTurnQueued == id { nextTurnQueued = nil }
    }

    private func dropQueued(_ id: String, via: String) {
        queuedRejected(id)
        SessionLog.shared.queue("dropped", "codex", chat: threadId, id: id, via: via)
        out.append(.queuedMessage(id: id, .dropped))
    }

    private func acknowledgeSteer(_ item: CodexItem, via: String) {
        turnUserItems.insert(item.id)
        let candidates = [item.raw["clientId"]?.string, item.id].compactMap { $0 }
        guard let id = candidates.first(where: { pendingSteer.contains($0) }) else { return }
        let firstPrompt = nextTurnQueued == id && turnUserItems.count == 1 && lastItem == nil
        queuedRejected(id)
        SessionLog.shared.queue("receipt", "codex", chat: threadId, id: id, via: via)
        if firstPrompt, let turn { out.append(.queuedMessage(id: id, .nextTurn(turn))) }
        else { out.append(.queuedMessage(id: id, .inTurn(after: lastItem))) }
    }

    private func remoteMessage(_ item: CodexItem) -> Bool {
        let ids = [item.raw["clientId"]?.string, item.id].compactMap { $0 }
        guard !turnUserItems.contains(item.id), !ids.contains(where: pendingSteer.contains) else { return false }
        let first = turnUserItems.isEmpty
        if first && !remoteTurn { return false }
        turnUserItems.insert(item.id)
        let (text, attachments) = Self.prompt(item.raw["content"] ?? [])
        guard !text.isEmpty || !attachments.isEmpty else { return true }
        if first, let turn {
            out.append(.userMessage(text: text, attachments: attachments, id: turn))
        } else {
            out.append(.messageQueued(id: item.id, text: text, attachments: attachments))
            out.append(.queuedMessage(id: item.id, .inTurn(after: lastItem)))
        }
        return true
    }

    private func itemCompleted(_ item: CodexItem, agent: AgentID) {
        if agent == .main, !replaying, item.type == "userMessage" { acknowledgeSteer(item, via: "item-completed") }
        let failed = ["failed", "declined"].contains(item.status ?? "")
        if !replaying { commands.completed(item, at: .now, into: &out) }
        inTurnOutput[item.id] = nil
        switch item.type {
        case "plan":
            if !streamedText.contains(item.id), let text = item.text, !text.isEmpty {
                out.append(.text(item.id, .plan, text, agent: agent))
            }
            if planMode && agent == .main && !replaying { out.append(.planReady) }
        case "agentMessage":
            if case .sub(let thread) = agent, let text = item.text, !text.isEmpty { lastText[thread] = text }
            if !streamedText.contains(item.id), let text = item.text, !text.isEmpty {
                if agent == .main, !finalMarked, (item.raw["phase"]?.string ?? phases[item.id]) == "final_answer" {
                    finalMarked = true
                    out.append(.finalAnswer(item.id))
                }
                out.append(.text(item.id, .answer, text, agent: agent))
            }
            if agent == .main, !turnItems.contains(where: { if case .message(item.id) = $0 { true } else { false } }) {
                turnItems.append(.message(item.id))
            }
        case "exitedReviewMode":
            if agent == .main, let text = item.raw["review"]?.string, !text.isEmpty {
                if !finalMarked {
                    finalMarked = true
                    out.append(.finalAnswer(item.id))
                }
                out.append(.text(item.id, .answer, text, agent: agent))
                turnItems.append(.message(item.id))
            }
        case "commandExecution":
            let aggregated = item.raw["aggregatedOutput"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if failed, item.exitCode == -1 {
                if !streamedOutput.contains(item.id), !aggregated.isEmpty {
                    out.append(.toolOutput(id: item.id, aggregated, agent: agent))
                }
                out.append(.toolStopped(id: item.id, agent: agent))
                break
            }
            let output =
                streamedOutput.contains(item.id) || (commands.isRow(item.id) && !replaying)
                ? nil : (!aggregated.isEmpty ? aggregated : "exit \(item.exitCode ?? 0)")
            let isError = (item.exitCode != nil && item.exitCode != 0) || failed
            out.append(.toolFinished(id: item.id, output: output, isError: isError, agent: agent))
        case "fileChange":
            let changes = FileChange.codex(item.raw["changes"])
            if !changes.isEmpty {
                out.append(.fileChanged(toolId: item.id, changes, agent: agent))
                if replaying {
                    replayChanges += changes
                } else {
                    files.record(changes)
                    files.keepPatch(item.raw["changes"])
                }
            }
            out.append(.toolFinished(id: item.id, output: item.status ?? "done", isError: failed, agent: agent))
        case "mcpToolCall", "webSearch":
            out.append(.toolFinished(id: item.id, output: item.status ?? "done", isError: failed, agent: agent))
        case "subAgentActivity", "collabAgentToolCall":
            agentItem(item, agent: agent)
        case "contextCompaction" where agent == .main:
            out.append(.compacted(at: .now, auto: !compactRequested))
            compacting = false
            compactRequested = false
        default:
            break
        }
        streamedText.remove(item.id)
        streamedOutput.remove(item.id)
        phases[item.id] = nil
    }

    private func tool(_ item: CodexItem) -> ToolCall? {
        switch item.type {
        case "commandExecution":
            let command = Self.command(item.raw) ?? item.command ?? ""
            let actions = item.raw["commandActions"]?.array ?? []
            if let read = Self.fileRead(command, actions: actions, cwd: item.raw["cwd"]?.string ?? folder.path) {
                return ToolCall(
                    id: item.id, name: "Read", detail: ToolText.relative(read.path, in: folder),
                    input: read.range.map { "\(read.path):\($0)" } ?? read.path, path: read.path, readOnly: true)
            }
            let readOnly = !actions.isEmpty && actions.allSatisfy { ["read", "search", "listFiles"].contains($0["type"]?.string ?? "") }
            return ToolCall(id: item.id, name: "Run", detail: command, input: command, readOnly: readOnly)
        case "fileChange":
            let paths = (item.raw["changes"]?.array ?? []).compactMap { $0["path"]?.string }
            return ToolCall(
                id: item.id, name: "Edit", detail: paths.map { ToolText.relative($0, in: folder) }.joined(separator: ", "),
                input: paths.joined(separator: "\n"), path: paths.count == 1 ? paths[0] : nil)
        case "mcpToolCall":
            return ToolCall(
                id: item.id, name: "\(item.raw["server"]?.string ?? "mcp").\(item.raw["tool"]?.string ?? "tool")",
                detail: String((item.raw["arguments"]?.compact ?? "").prefix(160)), input: item.raw["arguments"]?.pretty)
        case "webSearch":
            let query = item.raw["query"]?.string ?? ""
            return ToolCall(id: item.id, name: "Search", detail: query, input: query)
        default:
            return nil
        }
    }

    private func agentItem(_ item: CodexItem, agent: AgentID) {
        let raw = item.raw
        if item.type == "subAgentActivity" {
            guard let thread = raw["agentThreadId"]?.string else { return }
            spawn(thread, parent: agent, toolId: item.id, name: raw["agentPath"]?.string, prompt: nil, model: nil)
            switch raw["kind"]?.string {
            case "completed": finish(thread, .completed, by: item.id, source: .agentItem)
            case "interrupted": finish(thread, .stopped, by: item.id, source: .agentItem)
            case "errored", "failed": finish(thread, .failed, by: item.id, source: .agentItem, why: raw["message"]?.string)
            default: break
            }
            return
        }
        let receivers = raw["receiverThreadIds"]?.array?.compactMap(\.string) ?? []
        if raw["tool"]?.string == "resumeAgent" {
            for thread in receivers where finished.contains(thread) { resume(thread) }
        }
        if raw["tool"]?.string == "spawnAgent" {
            let fresh = raw["model"]?.string != nil || raw["reasoningEffort"]?.string != nil
            for thread in receivers {
                spawn(
                    thread, parent: agent, toolId: item.id, name: nil, prompt: raw["prompt"]?.string, model: raw["model"]?.string,
                    kind: fresh ? .fresh : nil)
            }
        }
        for (thread, state) in raw["agentsStates"]?.object ?? [:] {
            switch state["status"]?.string {
            case "completed": finish(thread, .completed, source: .agentItem)
            case "errored", "failed": finish(thread, .failed, source: .agentItem, why: state["message"]?.string)
            case "interrupted", "shutdown", "closed": finish(thread, .stopped, source: .agentItem)
            default: break
            }
        }
    }

    private func spawn(
        _ thread: String, parent: AgentID, toolId: String?, name: String?, prompt: String?, model: String?, kind: AgentKind? = nil
    ) {
        guard thread != threadId, !isAncestor(thread, of: parent) else { return }
        guard spawned.insert(thread).inserted else { return }
        parents[thread] = parent
        if !replaying { spawnedIn[thread] = parent.sub.flatMap { spawnedIn[$0] } ?? turn }
        let info = agentThreads[thread]
        let kind = kind ?? info?.forked.map { $0 ? AgentKind.fork : .fresh }
        let task = name.map { $0.split(separator: "/").last.map(String.init) ?? $0 }
        let shown = info?.nickname ?? info?.role ?? task ?? "Agent"
        let beside = info?.nickname != nil ? info?.role ?? task : info?.role != nil ? task : nil
        if !replaying { log.spawned("codex", chat: threadId, agent: thread, name: shown, background: false, parent: parent.sub) }
        out.append(
            .agentSpawned(
                AgentInfo(
                    id: thread, parent: parent, toolId: toolId, name: shown, type: beside, model: model, prompt: prompt,
                    background: false, kind: kind)))
    }

    private func isAncestor(_ thread: String, of agent: AgentID) -> Bool {
        var at = agent
        var seen: Set<String> = []
        while case .sub(let id) = at, seen.insert(id).inserted {
            if id == thread { return true }
            at = parents[id] ?? .main
        }
        return false
    }

    private func finish(
        _ thread: String, _ status: AgentStatus, by item: String? = nil, source: AgentLog.Source, via: String? = nil, why: String? = nil
    ) {
        if let item, let earlier = finishedBy.updateValue(item, forKey: thread), earlier != item {
            finished.remove(thread)
        }
        let said = status == .failed ? why.flatMap { $0.isEmpty ? nil : Self.cleanError($0) } : nil
        if let said, finished.contains(thread), failedUnsaid.remove(thread) != nil {
            return out.append(.agentFinished(id: thread, .failed, result: said))
        }
        guard finished.insert(thread).inserted else { return }
        if !replaying {
            log.status("codex", chat: threadId, agent: thread, to: AgentLog.name(status), source: source, via: via)
        }
        let info = agentThreads[thread]
        if info?.tokens != nil || info?.duration != nil {
            out.append(.agentProgress(id: thread, AgentProgress(tokens: info?.tokens, duration: info?.duration)))
        }
        let reason = status == .failed ? said ?? failures[thread] : nil
        if status == .failed, reason == nil { failedUnsaid.insert(thread) }
        let result = status == .failed ? reason ?? lastText[thread] : lastText[thread] ?? info?.result
        out.append(.agentFinished(id: thread, status, result: result))
    }

    func isFinished(_ thread: String) -> Bool { finished.contains(thread) }

    func terminalsListed(_ terminals: [JSONValue], owner: AgentID) { commands.listed(terminals, owner: owner, at: .now, into: &out) }

    func stopRequested(_ id: String) { commands.stopRequested(id) }

    func stopRefused(_ id: String) { commands.stopRefused(id) }

    func commandGone(_ id: String) { commands.gone(id, at: .now, into: &out) }

    package func relaunched() {
        for id in pendingSteer { out.append(.queuedMessage(id: id, .dropped)) }
        pendingSteer.removeAll()
        queuedInFlight.removeAll()
        nextTurnQueued = nil
        commands.endAll(at: .now, into: &out)
    }

    func cliExited(observed: Set<String>) {
        for id in unfinishedAgents() where !observed.contains(id) {
            finish(id, .stopped, source: .cliExited)
        }
    }

    func accountStopped(observed: Set<String>) {
        for id in unfinishedAgents() where !observed.contains(id) {
            finish(id, .stopped, source: .accountSwitch)
        }
        pending.removeAll()
        pendingSteer.removeAll()
        queuedInFlight.removeAll()
        nextTurnQueued = nil
        turn = nil
        commands.endAll(at: .now, preserving: observed, state: .stopped(by: .user), into: &out)
        out.append(.exited(status: 0))
    }

    private func outlived(_ parent: AgentID) {
        for thread in spawned.subtracting(finished).sorted() where parents[thread] == parent {
            if background.insert(thread).inserted {
                out.append(.agentBackgrounded(id: thread))
                if !replaying { log.backgrounded("codex", chat: threadId, agent: thread) }
            }
        }
    }

    func unfinishedAgents() -> [String] {
        spawned.subtracting(finished).sorted()
    }

    func agentEnded(_ thread: String, _ status: AgentStatus, _ info: CodexAgentThread, source: AgentLog.Source, via: String? = nil) {
        guard spawned.contains(thread) else { return }
        agentThreads[thread] = info
        finish(thread, status, source: source, via: via)
    }

    private func stopForeground() {
        let open = spawned.subtracting(finished).subtracting(background)
        var stopped: Set<String> = []
        var grew = true
        while grew {
            grew = false
            for thread in open.sorted() where !stopped.contains(thread) {
                let parent = parents[thread] ?? .main
                if parent == .main || parent.sub.map(stopped.contains) == true {
                    stopped.insert(thread)
                    grew = true
                }
            }
        }
        // Codex may report a child thread's end later, as an item of the next turn.
        for thread in stopped.sorted() {
            log.status("codex", chat: threadId, agent: thread, to: "stopped", source: .turnInterrupt)
            out.append(.agentFinished(id: thread, .stopped, result: nil))
        }
    }

    private func resume(_ thread: String) {
        finished.remove(thread)
        finishedBy[thread] = nil
        lastText[thread] = nil
        failures[thread] = nil
        failedUnsaid.remove(thread)
        out.append(.agentResumed(id: thread))
        if !replaying { log.resumed("codex", chat: threadId, agent: thread) }
    }

    func unseenAgents(in event: CodexEvent) -> [String] {
        let ids: [String] =
            switch event {
            case .itemStarted(let item), .itemCompleted(let item): Self.agents(in: item)
            case .subThread(let thread, _, _): [thread]
            default: []
            }
        return ids.filter { !spawned.contains($0) && lookedUp.insert($0).inserted }
    }

    package static func agents(in turns: [JSONValue]) -> [String] {
        turns.flatMap { $0["items"]?.array ?? [] }.flatMap { agents(in: CodexItem($0)) }
    }

    private static func agents(in item: CodexItem) -> [String] {
        switch item.type {
        case "subAgentActivity": item.raw["agentThreadId"]?.string.map { [$0] } ?? []
        case "collabAgentToolCall" where item.raw["tool"]?.string == "spawnAgent":
            item.raw["receiverThreadIds"]?.array?.compactMap(\.string) ?? []
        default: []
        }
    }

    package static func question(_ q: JSONValue) -> Approval.Question {
        Approval.Question(
            id: q["id"]?.string ?? "", text: q["question"]?.string ?? "", header: q["header"]?.string ?? "",
            options: ToolText.options(q["options"]), secret: q["isSecret"]?.bool ?? false, other: q["isOther"]?.bool ?? true)
    }

    private func approval(_ a: CodexApproval) -> Approval {
        let thread = a.params["threadId"]?.string
        let agent: AgentID = thread.map { $0 == threadId ? .main : .sub($0) } ?? .main
        func make(_ title: String, body: String? = nil, always: Bool = false, questions: [Approval.Question] = [],
                  changes: [FileChange] = []) -> Approval {
            Approval(
                id: a.id.compact, title: title, detail: a.reason, body: body, canAlwaysAllow: always,
                questions: questions, changes: changes, agent: agent)
        }
        switch a.kind {
        case .command:
            let line = Self.command(a.params) ?? a.command
            let critical = line.map { KoreAlwaysRule.critical($0, cwd: a.cwd ?? folder.path) } ?? false
            var ask = make("Run command?", body: line, always: !critical)
            if !critical, let prefix = a.proposedAmendment { ask.alwaysRule = prefix.joined(separator: " ") + " *" }
            let network = a.params["networkApprovalContext"].map { $0 != .null } ?? false
            ask.tool = network ? "commandExecution.network" : "commandExecution"
            ask.command = line
            ask.cwd = a.cwd ?? folder.path
            return ask
        case .fileChange:
            let changes = a.itemId.flatMap { itemChanges[$0] } ?? []
            let body = changes.map { ToolText.relative($0.path, in: folder) }.joined(separator: ", ")
            var ask = make("Apply file changes?", body: body.isEmpty ? nil : body, always: true, changes: changes)
            ask.tool = "fileChange"
            return ask
        case .permissions:
            var ask = make("Grant extra permissions?", body: a.params["permissions"]?.compact)
            ask.tool = "permissions"
            return ask
        case .mcpElicitation:
            var ask = make("Allow MCP request?")
            ask.signIn = true
            return ask
        case .userInput:
            return make("", questions: a.questions.map(Self.question))
        }
    }

    func agentTurns(_ turns: [JSONValue], agent thread: String) -> [ChatEvent] {
        let pending = out
        out = []
        replaying = true
        defer {
            out = pending
            replaying = false
        }
        for item in turns.flatMap({ $0["items"]?.array ?? [] }).map(CodexItem.init) where item.type != "userMessage" {
            itemStarted(item, agent: .sub(thread))
            itemCompleted(item, agent: .sub(thread))
        }
        return out
    }

    private func reportContext(_ used: Int, at date: Date) {
        let usage = ContextUsage(used: used, window: contextWindow, autoCompacts: nil, at: date)
        if let last = reportedContext, last.used == usage.used, last.window == usage.window { return }
        reportedContext = usage
        out.append(.contextUsage(usage))
    }

    func userChanged(mode id: String) { setMode(id, .user, at: .now) }

    func userChanged(window: Int) {
        contextWindow = window
        if let contextUsed { reportContext(contextUsed, at: .now) }
    }

    func userChanged(plan on: Bool) { setPlan(on, .user, at: .now) }

    private func apply(_ settings: CodexTurnSettings, _ source: ModeSource, at date: Date) {
        setMode(settings.permissions.rawValue, source, at: date)
        setPlan(settings.plan, source, at: date)
    }

    private func setMode(_ new: String, _ source: ModeSource, at date: Date) {
        guard new != mode else { return }
        let previous = mode
        mode = new
        out.append(.modeChanged(ModeChange(mode: new, previous: previous, source: previous == nil ? .session : source, at: date)))
    }

    private func setPlan(_ on: Bool, _ source: ModeSource, at date: Date) {
        guard !planKnown || on != planMode else { return }
        let first = !planKnown
        planKnown = true
        planMode = on
        out.append(.planModeChanged(PlanModeChange(on: on, source: first ? .session : source, at: date)))
    }

    package struct Carried: Sendable {
        package var mode: String?
        package var planMode: Bool
        var planKnown: Bool
        package var spawned: Set<String>
        package var finished: Set<String>
        package var background: Set<String> = []
        package var lastText: [String: String]
        package var contextUsed: Int?
        package var contextWindow: Int?
    }

    package struct Replayed: Sendable {
        package let events: [ChatEvent]
        package var carried: Carried
    }

    package static func replayed(
        _ turns: [JSONValue], rollout: CodexRollout, folder: URL, agents: [String: CodexAgentThread] = [:]
    ) async -> Replayed {
        await Task.detached(priority: .userInitiated) {
            let translator = CodexTranslator(folder: folder)
            translator.agentThreads = agents
            translator.recordedChanges = TurnChangeLog.lookup(folder: folder)
            let context = rollout.lastTokens.map { (used: $0, window: rollout.contextWindow) }
            let events = translator.replay(turns, settings: rollout.turnSettings, context: context)
            return Replayed(
                events: events,
                carried: Carried(
                    mode: translator.mode, planMode: translator.planMode, planKnown: translator.planKnown,
                    spawned: translator.spawned, finished: translator.finished, background: translator.background,
                    lastText: translator.lastText, contextUsed: translator.contextUsed, contextWindow: translator.contextWindow))
        }.value
    }

    package static func agentHistory(
        _ turns: [JSONValue], agent thread: String, folder: URL, agents: [String: CodexAgentThread]
    ) async -> Replayed {
        await Task.detached(priority: .userInitiated) {
            let translator = CodexTranslator(folder: folder)
            translator.agentThreads = agents
            let events = translator.agentTurns(turns, agent: thread)
            return Replayed(
                events: events,
                carried: Carried(
                    mode: nil, planMode: false, planKnown: false, spawned: translator.spawned, finished: translator.finished,
                    lastText: translator.lastText, contextUsed: nil, contextWindow: nil))
        }.value
    }

    package func adopt(_ replayed: Carried, history: Bool = false) {
        spawned.formUnion(replayed.spawned)
        finished.formUnion(replayed.finished)
        background.formUnion(replayed.background)
        childRan.formUnion(replayed.spawned)
        lastText.merge(replayed.lastText) { live, _ in live }
        guard !history else { return }
        if replayed.planKnown {
            planMode = replayed.planMode
            planKnown = true
        }
        mode = replayed.mode ?? mode
        contextUsed = replayed.contextUsed ?? contextUsed
        contextWindow = replayed.contextWindow ?? contextWindow
        if let used = contextUsed { reportedContext = ContextUsage(used: used, window: contextWindow, autoCompacts: nil, at: .now) }
    }

    package func replay(_ turns: [JSONValue], settings: [String: CodexTurnSettings] = [:], context: (used: Int, window: Int?)? = nil) -> [ChatEvent] {
        replaying = true
        defer { replaying = false }
        for turn in turns {
            let id = turn["id"]?.string ?? ToolText.newID()
            let start = Self.date(turn["startedAt"]) ?? .now
            if let settings = settings[id] { apply(settings, .user, at: start) }
            openTurn(id, at: start)
            var sawPrompt = false
            var previous: String?
            for item in (turn["items"]?.array ?? []).map(CodexItem.init) {
                if item.type == "userMessage" {
                    let (text, attachments) = Self.prompt(item.raw["content"] ?? [])
                    let first = !sawPrompt
                    sawPrompt = true
                    if !text.isEmpty || !attachments.isEmpty {
                        if first {
                            out.append(.userMessage(text: text, attachments: attachments, id: id))
                        } else {
                            let taken = item.raw["clientId"]?.string ?? item.id
                            out.append(.messageQueued(id: taken, text: text, attachments: attachments))
                            out.append(.queuedMessage(id: taken, .inTurn(after: previous)))
                        }
                    }
                } else if item.type == "contextCompaction" {
                    out.append(.compacted(at: Self.date(turn["startedAt"]) ?? .now))
                } else {
                    previous = item.id
                    itemStarted(item, agent: .main)
                    itemCompleted(item, agent: .main)
                    commands.replayed(item, turnStart: start, turnDuration: turn["durationMs"]?.int, owner: .main, folder: folder, into: &out)
                }
            }
            var outcome: TurnOutcome =
                switch turn["status"]?.string {
                case "interrupted": .interrupted
                case "failed": .failed(Self.cleanError(turn["error"]?["message"]?.string ?? "Turn failed"))
                default: .completed
                }
            if case .failed(let message) = outcome, !sawPrompt,
                turn["error"]?["message"]?.string?.hasPrefix("Error running remote compact task") == true
                    || (turn["items"]?.array ?? []).contains(where: { $0["type"]?.string == "contextCompaction" })
            {
                out.append(.compactionFailed(message))
                outcome = .completed
            }
            finishTurn(id, outcome, duration: turn["durationMs"]?.int.map { .milliseconds($0) })
            if outcome != .interrupted, turn["status"]?.string != "inProgress" { outlived(.main) }
        }
        if let context {
            contextUsed = context.used
            contextWindow = context.window ?? contextWindow
            reportContext(context.used, at: Self.date(turns.last?["completedAt"]) ?? .now)
        }
        return take().events
    }

    package static func prompt(_ content: JSONValue) -> (text: String, attachments: [SentAttachment]) {
        let text = content.array?.compactMap { $0["text"]?.string }.filter { !Attachments.isFileNote($0) }
            .joined(separator: "\n") ?? ""
        return (text, attachments(content))
    }

    private static func attachments(_ content: JSONValue) -> [SentAttachment] {
        (content.array ?? []).compactMap { item in
            guard let path = item["path"]?.string, ["localImage", "mention"].contains(item["type"]?.string ?? "") else {
                return nil
            }
            let url = URL(fileURLWithPath: path)
            return SentAttachment(name: url.lastPathComponent, kind: Attachments.kind(of: url), url: url, image: nil)
        }
    }

    package static func date(_ json: JSONValue?) -> Date? {
        if let n = json?.double { return Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n) }
        return ClaudeTranslator.date(json)
    }

    package static func command(_ json: JSONValue) -> String? {
        if let actions = json["commandActions"]?.array, actions.count == 1, let c = actions[0]["command"]?.string {
            return c
        }
        return json["command"]?.string
    }

    private static let readers: Set<String> = ["cat", "sed", "head", "tail", "nl"]

    package static func fileRead(_ command: String, actions: [JSONValue], cwd: String) -> (path: String, range: String?)? {
        guard actions.count == 1, actions[0]["type"]?.string == "read", let path = actions[0]["path"]?.string,
            !path.isEmpty, command.rangeOfCharacter(from: CharacterSet(charactersIn: "|;&<>`$")) == nil
        else { return nil }
        let words = command.split(separator: " ").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }
        guard let program = words.first, readers.contains(program) else { return nil }
        if program == "sed", !(words.contains("-n") && words.contains { $0.hasSuffix("p") && $0.first?.isNumber == true }) {
            return nil
        }
        let absolute = path.hasPrefix("/") ? path : (cwd as NSString).appendingPathComponent(path)
        // Codex reports /tmp paths where the folder is /private/tmp; resolve both the same way.
        return (realPath(absolute), lineRange(program, words))
    }

    private static func lineRange(_ program: String, _ words: [String]) -> String? {
        switch program {
        case "sed":
            guard let spec = words.first(where: { $0.hasSuffix("p") && $0.first?.isNumber == true }) else { return nil }
            let bounds = spec.dropLast().split(separator: ",").compactMap { Int($0) }
            return bounds.count == 2 ? "\(bounds[0])–\(bounds[1])" : bounds.first.map(String.init)
        case "head":
            if let i = words.firstIndex(of: "-n"), i + 1 < words.count, let n = Int(words[i + 1]) { return "1–\(n)" }
            if let flag = words.first(where: { $0.hasPrefix("-") }), let n = Int(flag.dropFirst()) { return "1–\(n)" }
            return nil
        default:
            return nil
        }
    }

    package static func threadName(_ json: JSONValue?) -> String? {
        guard let name = json?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    static func cleanError(_ raw: String) -> String { CodexError.readable(raw) }
}
