import AgentTools
import Foundation
import KoreCore

package final class ClaudeTranslator {
    package enum Followup {
        case peer(uuid: String, turn: TurnID)
        case cliTurn(TurnID, startedAt: Date)
        case changes(TurnID, key: String?, Task<[FileChange], Never>)
        case contextUsage
    }

    package let files: TurnFiles
    private let folder: URL
    package private(set) var sessionId: String?
    private var pending: [String: PermissionRequest] = [:]

    private var out: [ChatEvent] = []
    private var followups: [Followup] = []
    private var replaying = false
    var askedTitles: [String] = []
    private var turnEnded = false
    private var authRefused: String?
    private var limitRejected: Date?
    private var refused: Refusal?
    private var replayChanges: [FileChange] = []
    private var reading = false
    // A live sub-agent's messages can arrive twice (tailed transcript and stdout); dedupe by id and text.
    private var seen: Set<String> = []
    private var deduplicating = true

    private func firstTime(_ key: String, _ agent: AgentID) -> Bool {
        guard case .sub(let id) = agent, deduplicating else { return true }
        return seen.insert(id + "|" + key).inserted
    }

    private var block: (id: BlockID, kind: TextKind)?

    package private(set) var turn: TurnID?
    private var turnKey: String?
    private var recordedChanges: TurnChangeLog.Lookup?
    private var lastItem: String?
    var pendingQueued: Set<String> = []
    private var deliveredQueued: Set<String> = []
    var remoteActive = false
    private var ownSends: Set<String> = []
    private var remoteTurns: Set<String> = []
    private var remoteEchoes: [String: JSONValue] = [:]
    private var turnStart = Date()
    private var turnItems: [TurnItem] = []
    private enum TurnItem { case answer(BlockID), tool }

    private var toolAgent: [String: AgentID] = [:]
    private var agentInputs: [String: JSONValue] = [:]
    private var taskTool: [String: String] = [:]
    private var spawned: Set<String> = []
    private var background: Set<String> = []
    private var finished: [String: Bool] = [:]
    private(set) var agentFiles: [String: String] = [:]
    private var sendCalls: [String: String] = [:]
    // Claude reports a SendMessage-resumed agent under the SendMessage call's id, with the agent's task id.
    private var resumedBy: [String: String] = [:]

    package static let agentTools: Set<String> = ["Agent", "Task"]
    private var turnAgents: Set<String> = []
    package var log: AgentLog = .shared
    package private(set) var commands = ClaudeCommands()

    private var eventTime: Date { replaying ? replayTime : .now }

    // Claude reports each mode change as system/status (and init) but never why.
    package private(set) var mode: String?
    private var requestedMode: String?
    private var modeCall: (id: String, tool: String, agent: AgentID)?
    private var modeCalls: [String: (tool: String, agent: AgentID)] = [:]
    private var replayTime = Date()
    private var replayExitMode: String?
    static let modeTools: Set<String> = ["EnterPlanMode", "ExitPlanMode"]

    private var model: String?
    private var contextUsed: Int?
    private var contextWindow: Int?
    private var autoCompacts: Bool?
    private var reportedContext: ContextUsage?
    var compactRequested = false
    private var compactResultDue = false
    private var openedBeforeCompactResult: TurnID?
    private var retrying = false
    private var awaitingSummary = false

    package init(folder: URL, sessionId: String?) {
        self.folder = folder
        self.sessionId = sessionId
        files = TurnFiles(folder: folder)
    }

    package func take() -> (events: [ChatEvent], followups: [Followup]) {
        defer {
            out = []
            followups = []
        }
        return (out, followups)
    }

    func compactSent(_ sent: Bool = true) {
        compactRequested = sent
        compactResultDue = sent
        openedBeforeCompactResult = nil
    }

    package func request(_ id: String) -> PermissionRequest? { pending.removeValue(forKey: id) }

    package func taskId(forAgent id: String) -> String? { taskTool.first { $0.value == id }?.key }

    func isFinished(_ agent: String) -> Bool { finished[agent] != nil }

    package func openTurn(_ origin: TurnOrigin, at date: Date = .now, id: TurnID = ToolText.newID()) {
        guard turn == nil else { return }
        turn = id
        lastItem = nil
        turnStart = date
        turnItems = []
        block = nil
        turnKey = nil
        turnAgents = []
        if replaying { replayChanges = [] } else { files.begin() }
        if compactResultDue, origin == .user { openedBeforeCompactResult = id }
        out.append(.turnStarted(id, origin: origin, at: date))
    }

    func openCLITurn() {
        guard turn == nil, !replaying else { return }
        openTurn(.cli)
        if let turn { followups.append(.cliTurn(turn, startedAt: turnStart)) }
    }

    package func startQueuedTurn(_ queued: String) {
        let id = ToolText.newID()
        out.append(.queuedMessage(id: queued, .nextTurn(id)))
        openTurn(.user, id: id)
    }

    func ownSend(_ id: String = UUID().uuidString.lowercased()) -> String {
        if remoteActive { ownSends.insert(id) }
        return id
    }

    private func remoteEcho(_ uuid: String, _ content: JSONValue) {
        if ownSends.remove(uuid) != nil || deliveredQueued.contains(uuid) { return }
        if remoteTurns.remove(uuid) != nil {
            remotePrompt(content, id: uuid)
        } else if turn != nil {
            let text = Self.promptText(content) ?? ""
            let attachments = Self.attachments(content)
            guard !text.isEmpty || !attachments.isEmpty else { return }
            out.append(.messageQueued(id: uuid, text: text, attachments: attachments))
            out.append(.queuedMessage(id: uuid, .inTurn(after: lastItem)))
        } else {
            remoteEchoes[uuid] = content
        }
    }

    private func remotePrompt(_ content: JSONValue, id: String) {
        let text = Self.promptText(content) ?? ""
        let attachments = Self.attachments(content)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        out.append(.userMessage(text: text, attachments: attachments, id: id))
    }

    package func launching() { turnEnded = false }

    func abandonTurn() {
        guard let turn else { return }
        out.append(.turnFinished(turn, .completed, duration: nil))
        files.discard()
        self.turn = nil
    }

    private func finishTurn(_ outcome: TurnOutcome, duration: Duration?) {
        if case .interrupted = outcome, !replaying {
            stopForeground()
            commands.turnInterrupted(at: .now, into: &out)
        } else {
            commands.interrupting = false
        }
        turnAgents = []
        if !replaying { turnEnded = true }
        if let answer = finalAnswer() { out.append(.finalAnswer(answer)) }
        out.append(.turnFinished(turn, outcome, duration: duration))
        if let turn {
            if replaying {
                let changes = turnKey.flatMap { recordedChanges?.changes($0) } ?? FileChange.mergedByPath(replayChanges)
                if !changes.isEmpty { out.append(.turnChanges(turn, changes)) }
            } else {
                followups.append(.changes(turn, key: turnKey, files.finish(key: turnKey ?? turn, session: sessionId)))
            }
        }
        turn = nil
        turnItems = []
        block = nil
    }

    private func stopForeground() {
        let open = turnAgents.filter { finished[$0] == nil && !background.contains($0) }
        var stopped: Set<String> = []
        var grew = true
        while grew {
            grew = false
            for id in open where !stopped.contains(id) {
                let parent = toolAgent[id] ?? .main
                if parent == .main || parent.sub.map(stopped.contains) == true {
                    stopped.insert(id)
                    grew = true
                }
            }
        }
        for id in stopped.sorted() { agentEnded(id, .stopped, source: .turnInterrupt) }
    }

    private func finalAnswer() -> BlockID? {
        let lastTool = turnItems.lastIndex { if case .tool = $0 { true } else { false } }
        for item in turnItems[(lastTool.map { $0 + 1 } ?? 0)...] {
            if case .answer(let id) = item { return id }
        }
        return nil
    }

    package func translate(_ event: ClaudeEvent) {
        switch event {
        case .sessionStarted(let info):
            identify(info.sessionId)
            model = info.model ?? model
            if let reported = info.permissionMode { setMode(reported, .user, at: .now) }
        case .conversationReset(let id, _):
            guard !id.isEmpty, id != sessionId else { break }
            sessionId = id
            out.append(.conversationReset(id))
        case .permissionModeChanged(let reported):
            modeReported(reported)
        case .textDelta(let text, nil):
            openCLITurn()
            stream(.answer, text)
        case .thinkingDelta(let text, nil):
            openCLITurn()
            stream(.thinking, text)
        case .authFailed(let said):
            if replaying { assistant([.text(said)], agent: .main) } else { authRefused = said }
        case .assistant(let messageId, let blocks, let parent, let usage):
            if parent == nil { openCLITurn() }
            if parent == nil, turn != nil, turnKey == nil { turnKey = messageId }
            assistant(blocks, agent: agentID(parent))
            if parent == nil, let usage { context(usage) }
            if let usage, !replaying, let request = Self.request(messageId, usage, model: model, agent: agentID(parent).sub) {
                out.append(.requestUsage(request))
            }
        case .user(let blocks, let parent, let result):
            if awaitingSummary, parent == nil, blocks.count == 1, case .text(let text) = blocks[0], !text.hasPrefix("<") {
                awaitingSummary = false
                out.append(.compactionSummary(text))
                return
            }
            toolResults(blocks, result, agent: agentID(parent))
        case .permissionRequest(let request):
            pending[request.id] = request
            out.append(.approvalRequested(approval(request)))
        case .permissionCancelled(let id):
            let ask = pending.removeValue(forKey: id)
            out.append(.approvalWithdrawn(id))
            if let ask, ask.personOnly, !commands.interrupting {
                out.append(.notice("Timed out: \(ClaudeAutoStops.oneLine(ask.input["command"]?.string ?? ask.toolName, max: 120)) wasn't run"))
            }
        case .commandStarted(let id, let session):
            if sessionId == nil, let session { identify(session) }
            if deliveredQueued.remove(id) != nil || ownSends.contains(id) { return }
            if pendingQueued.remove(id) != nil {
                if turn == nil {
                    startQueuedTurn(id)
                } else {
                    out.append(.queuedMessage(id: id, .inTurn(after: lastItem)))
                }
                return
            }
            let opened = turn == nil
            openTurn(.cli)
            if remoteActive, opened {
                if let content = remoteEchoes.removeValue(forKey: id) { remotePrompt(content, id: id) } else { remoteTurns.insert(id) }
            }
            if let turn { followups.append(.peer(uuid: id, turn: turn)) }
        case .turnCompleted(let result):
            pending.removeAll()
            awaitingSummary = false
            let models = result.raw["modelUsage"]
            if let usage = model.flatMap({ models?[$0] }) ?? models?.object?.values.first(where: { $0["contextWindow"] != nil }),
                let window = usage["contextWindow"]?.int
            {
                contextWindow = Self.effectiveWindow(window, maxOutput: usage["maxOutputTokens"]?.int ?? 0)
                if let used = contextUsed { reportContext(used, at: .now) }
            }
            if compactResultDue {
                compactResultDue = false
                let opened = openedBeforeCompactResult
                openedBeforeCompactResult = nil
                if let opened, opened == turn { return }
            }
            var outcome: TurnOutcome =
                !result.isError
                ? .completed
                : result.subtype == "error_during_execution" ? .interrupted : .failed(result.result ?? result.subtype)
            if let said = authRefused {
                authRefused = nil
                outcome = .authFailed(said.isEmpty ? result.result ?? "" : said)
            }
            if case .failed(let message) = outcome, let hit = PlanLimitHit.claude(message, rejected: limitRejected) {
                outcome = .limited(message, resetsAt: hit.resetsAt)
            }
            limitRejected = nil
            if case .failed = outcome, let refused, let turn { out.append(.refused(turn, refused)) }
            refused = nil
            finishTurn(outcome, duration: result.durationMs.map { .milliseconds($0) })
        case .raw(let json):
            raw(json)
        case .userEcho(let uuid, let content, let synthetic):
            if let uuid, turn != nil, pendingQueued.remove(uuid) != nil {
                deliveredQueued.insert(uuid)
                out.append(.queuedMessage(id: uuid, .inTurn(after: lastItem)))
            } else if remoteActive, !synthetic, let uuid, let content {
                remoteEcho(uuid, content)
            }
        case .commandCancelled(let id):
            if pendingQueued.remove(id) != nil { out.append(.queuedMessage(id: id, .dropped)) }
        case .exited(let status):
            pending.removeAll()
            for id in pendingQueued { out.append(.queuedMessage(id: id, .dropped)) }
            pendingQueued.removeAll()
            turn = nil
            turnItems = []
            block = nil
            compactResultDue = false
            openedBeforeCompactResult = nil
            commands.endAll(at: .now, into: &out)
            out.append(.exited(status: status))
        default:
            break
        }
    }

    private func identify(_ id: String) {
        guard !id.isEmpty, id != sessionId else { return }
        sessionId = id
        out.append(.sessionIdentified(id))
    }

    private func stream(_ kind: TextKind, _ text: String) {
        guard !text.isEmpty else { return }
        if block?.kind != kind {
            let id = ToolText.newID()
            block = (id, kind)
            lastItem = id
            if kind == .answer { turnItems.append(.answer(id)) }
        }
        out.append(.text(block!.id, kind, text))
    }

    private func assistant(_ blocks: [ContentBlock], agent: AgentID) {
        if agent != .main || block == nil {
            for case .text(let text) in blocks where !text.isEmpty && firstTime("text:" + text, agent) {
                let id = ToolText.newID()
                out.append(.text(id, .answer, text, agent: agent))
                if agent == .main {
                    turnItems.append(.answer(id))
                    lastItem = id
                }
            }
        }
        if agent == .main { block = nil }
        for case .toolUse(let id, let name, let input) in blocks where firstTime("start:" + id, agent) {
            toolAgent[id] = agent
            commands.call(id, name, input, agent: agent, at: eventTime)
            if Self.agentTools.contains(name) { agentInputs[id] = input }
            if name == "SendMessage", let to = input["to"]?.string { sendCalls[id] = to }
            if Self.modeTools.contains(name) {
                if replaying { modeCalls[id] = (name, agent) } else { modeCall = (id, name, agent) }
            }
            out.append(.toolStarted(Self.toolCall(id, name, input, in: folder), agent: agent))
            if replaying, Self.agentTools.contains(name) { spawn(id) }
            if agent == .main {
                turnItems.append(.tool)
                lastItem = id
            }
        }
    }

    private func toolResults(_ blocks: [ContentBlock], _ result: JSONValue?, agent: AgentID) {
        var first: String?
        var firstFailed = false
        for case .toolResult(let id, let content, let isError) in blocks where firstTime("end:" + id, agent) {
            if first == nil {
                first = id
                firstFailed = isError
            }
            // An erroring Agent call ended its agent; its result doesn't mention the agent and may never come.
            if isError, agentInputs[id] != nil {
                let said = Self.text(of: content)
                let stopped = said.hasPrefix(Self.stoppedCall) || said.hasPrefix(Self.deniedCall)
                agentFailed(id, stopped ? .stopped : .failed)
            }
            if modeCall?.id == id { modeCall = nil }
            if replaying, !isError, let call = modeCalls.removeValue(forKey: id) {
                if call.tool == "EnterPlanMode" {
                    setMode("plan", .agent(.enteredPlanMode, call.agent), at: replayTime)
                } else {
                    if let target = replayExitMode, target != "plan" {
                        setMode(target, .agent(.planApproved, call.agent), at: replayTime)
                    }
                }
            }
            let output = Self.text(of: content)
            if isError, output.hasPrefix(Self.stoppedCall) {
                out.append(.toolStopped(id: id, agent: agent))
            } else {
                out.append(.toolFinished(id: id, output: output, isError: isError, agent: agent))
            }
            commands.result(
                id, text: output, isError: isError, result: id == first ? result : nil, folder: folder, session: sessionId,
                at: eventTime, into: &out)
        }
        guard let id = first, let result else { return }
        if let change = FileChange(claudeToolResult: result) {
            out.append(.fileChanged(toolId: id, [change], agent: agent))
            if reading {
            } else if replaying {
                replayChanges.append(change)
            } else {
                files.record([change])
                if let path = result["filePath"]?.string, let original = result["originalFile"] {
                    files.keep(path, before: original.string.map { Data($0.utf8) })
                }
            }
        } else if agentInputs[id] != nil {
            if !firstFailed { agentReturned(id, result) }
        } else if let to = sendCalls.removeValue(forKey: id) {
            messageSent(id, to: to, result)
        }
    }

    private func raw(_ json: JSONValue) {
        if retrying, ["stream_event", "assistant", "result"].contains(json["type"]?.string ?? "") {
            retrying = false
            out.append(.connection(.ok))
        }
        switch json["type"]?.string {
        case "rate_limit_event":
            if let reset = PlanLimitHit.claudeRejected(json) { limitRejected = reset }
        case "stream_event":
            if json["event"]?["type"]?.string == "content_block_start", json["parent_tool_use_id"]?.string == nil {
                block = nil
            }
        case "system":
            switch json["subtype"]?.string {
            case "model_refusal_no_fallback":
                refused = Refusal(
                    category: (json["api_refusal_category"] ?? json["apiRefusalCategory"])?.string,
                    model: (json["original_model"] ?? json["originalModel"])?.string)
            case "model_refusal_fallback":
                if let from = (json["original_model"] ?? json["originalModel"])?.string,
                    let to = (json["fallback_model"] ?? json["fallbackModel"])?.string
                {
                    out.append(.notice("\(Refusal.name(from)) flagged this · \(Refusal.name(to)) took it on"))
                }
            case "session_title_changed":
                if let title = json["title"]?.string, !title.allSatisfy(\.isWhitespace) {
                    if let asked = askedTitles.firstIndex(of: title) {
                        askedTitles.removeSubrange(...asked)
                        out.append(.titleChanged(title, rename: true))
                    } else {
                        out.append(turnEnded ? .titleChanged(title, rename: true) : .titleAnnounced(title))
                    }
                }
            case "api_retry":
                retrying = true
                out.append(.connection(.retrying(attempt: json["attempt"]?.int, of: json["max_retries"]?.int)))
            case "status" where json["status"]?.string == "requesting" && turn == nil:
                openCLITurn()
            case "compact_boundary":
                out.append(.compacted(at: .now, from: Self.preTokens(json), auto: Self.autoCompacted(json)))
                compactRequested = false
                awaitingSummary = true
                followups.append(.contextUsage)
            case "status" where json["status"]?.string == "compacting":
                out.append(.compactionStarted(auto: !compactRequested))
            case "status" where json["compact_result"]?.string.map({ $0 != "success" }) == true:
                compactRequested = false
                out.append(.compactionFailed(json["compact_error"]?.string ?? "Compaction \(json["compact_result"]?.string ?? "failed")"))
            case "task_started" where json["task_type"]?.string.map { !$0.contains("agent") } ?? false:
                let owner = json["parent_task_id"]?.string.flatMap { agent(forTask: $0) }.map(AgentID.sub)
                commands.taskStarted(json, owner: owner, folder: folder, session: sessionId, at: .now, into: &out)
            case "task_updated" where json["task_id"]?.string.map(commands.knows) == true:
                commands.taskUpdated(json, at: .now, into: &out)
            case "task_notification" where json["task_id"]?.string.map(commands.knows) == true:
                commands.notification(
                    task: json["task_id"]?.string ?? "", status: json["status"]?.string, summary: json["summary"]?.string,
                    file: json["output_file"]?.string, at: .now, into: &out)
            case "background_tasks_changed":
                commands.liveTasks((json["tasks"]?.array ?? []).compactMap { $0["task_id"]?.string }, at: .now, into: &out)
            case "task_started" where !(json["task_type"]?.string.map { !$0.contains("agent") } ?? false):
                let tool = json["tool_use_id"]?.string ?? json["task_id"]?.string ?? ""
                if let task = json["task_id"]?.string, let agent = agent(forTask: task) {
                    if tool != agent { resumedBy[tool] = agent }
                    taskTool[task] = agent
                    resume(agent)
                    break
                }
                if let task = json["task_id"]?.string { taskTool[task] = tool }
                spawn(
                    tool, name: json["description"]?.string, type: json["subagent_type"]?.string,
                    prompt: json["prompt"]?.string, background: json["is_backgrounded"]?.bool)
            case "task_progress" where spawned.contains(agent(ofTask: json)):
                let usage = json["usage"]
                out.append(
                    .agentProgress(
                        id: agent(ofTask: json),
                        AgentProgress(
                            tokens: usage?["total_tokens"]?.int, tools: usage?["tool_uses"]?.int,
                            duration: usage?["duration_ms"]?.int.map { .milliseconds($0) },
                            lastTool: json["last_tool_name"]?.string)))
            case "task_updated":
                finishAgent(agent(ofTask: json), status: json["patch"]?["status"]?.string, result: nil, source: .taskUpdate)
            case "task_notification":
                finishAgent(agent(ofTask: json), status: json["status"]?.string, result: json["summary"]?.string, source: .notification)
            default:
                break
            }
        default:
            break
        }
    }

    private func agent(ofTask json: JSONValue) -> String {
        json["task_id"]?.string.flatMap { taskTool[$0] } ?? json["tool_use_id"]?.string.map { resumedBy[$0] ?? $0 }
            ?? json["task_id"]?.string ?? ""
    }

    private func agent(forTask task: String) -> String? {
        let agent = taskTool[task] ?? agentFiles.first { $0.value == task }?.key
        return agent.flatMap { spawned.contains($0) ? $0 : nil }
    }

    private func agentID(_ parent: String?) -> AgentID {
        parent.map { .sub(resumedBy[$0] ?? $0) } ?? .main
    }

    private func resume(_ id: String) {
        finished[id] = nil
        out.append(.agentResumed(id: id))
        if !replaying { log.resumed("claude", chat: sessionId, agent: id) }
    }

    private func messageSent(_ call: String, to target: String, _ result: JSONValue) {
        guard result["success"]?.bool == true else { return }
        let message = result["message"]?.string ?? ""
        guard let task = result["resumedAgentId"]?.string ?? (message.contains("resumed from transcript") ? target : nil),
            let agent = agent(forTask: task) ?? (spawned.contains(task) ? task : nil)
        else { return }
        resumedBy[call] = agent
        resume(agent)
    }

    private func spawn(_ id: String, name: String? = nil, type: String? = nil, prompt: String? = nil, background: Bool? = nil) {
        guard !id.isEmpty, spawned.insert(id).inserted else { return }
        let input = agentInputs[id]
        let flag = input?["run_in_background"]
        let background = background ?? flag?.bool ?? (flag?.string == "true")
        if background { self.background.insert(id) }
        let shown = name ?? input?["description"]?.string ?? "Agent"
        let type = type ?? input?["subagent_type"]?.string
        if !replaying {
            if turn != nil { turnAgents.insert(id) }
            log.spawned("claude", chat: sessionId, agent: id, name: shown, background: background, parent: toolAgent[id]?.sub)
        }
        out.append(
            .agentSpawned(
                AgentInfo(
                    id: id, parent: toolAgent[id] ?? .main, toolId: id,
                    name: shown, type: type, model: input?["model"]?.string,
                    prompt: prompt ?? input?["prompt"]?.string, background: background,
                    kind: type == "fork" ? .fork : .fresh)))
    }

    func unfinishedAgents() -> [(id: String, background: Bool)] {
        spawned.filter { finished[$0] == nil }.map { ($0, background.contains($0)) }
    }

    func agentEnded(
        _ id: String, _ status: AgentStatus, duration: Duration? = nil, tokens: Int? = nil, source: AgentLog.Source, via: String? = nil
    ) {
        guard spawned.contains(id), finished[id] == nil else { return }
        finished[id] = false
        log.status("claude", chat: sessionId, agent: id, to: AgentLog.name(status), source: source, via: via)
        if duration != nil || tokens != nil {
            out.append(.agentProgress(id: id, AgentProgress(tokens: tokens, duration: duration, approximate: tokens != nil)))
        }
        out.append(.agentFinished(id: id, status, result: nil))
    }

    private func finishAgent(_ id: String, status: String?, result: String?, source: AgentLog.Source) {
        guard spawned.contains(id), let status = status.flatMap(Self.agentStatus) else { return }
        switch finished[id] {
        case nil: if !replaying { log.status("claude", chat: sessionId, agent: id, to: AgentLog.name(status), source: source) }
        case false? where result != nil: break
        default: return
        }
        finished[id] = result != nil
        out.append(.agentFinished(id: id, status, result: result))
    }

    private func agentFailed(_ id: String, _ status: AgentStatus) {
        spawn(id)
        guard finished[id] == nil else { return }
        finished[id] = false
        if !replaying { log.status("claude", chat: sessionId, agent: id, to: AgentLog.name(status), source: .toolResultError) }
        out.append(.agentFinished(id: id, status, result: nil))
    }

    private func agentReturned(_ id: String, _ result: JSONValue) {
        if let file = result["agentId"]?.string { agentFiles[id] = file }
        let status = result["status"]?.string ?? "completed"
        if result["isAsync"]?.bool == true { background.insert(id) }
        spawn(id)
        guard status != "async_launched" else { return }
        defer { finishAgent(id, status: status, result: result["content"].map(Self.text(of:)), source: .toolResult) }
        guard finished[id] == nil else { return }
        out.append(
            .agentProgress(
                id: id,
                AgentProgress(
                    tokens: result["totalTokens"]?.int, tools: result["totalToolUseCount"]?.int,
                    duration: result["totalDurationMs"]?.int.map { .milliseconds($0) }, lastTool: nil)))
    }

    // stdout's task_notification lacks the result; the <task-notification> prompt has it.
    func taskNotification(_ entry: JSONValue) {
        if let text = ClaudeHistory.notificationText(entry) { taskNotification(text: text) }
    }

    // Claude's launch scan marks tasks it didn't see finish as stopped, even agents another client still runs.
    func taskNotification(text: String) {
        guard text.contains("<task-notification>") else { return }
        if let task = Self.tag("task-id", in: text), commands.knows(task) {
            commands.notification(
                task: task, status: Self.tag("status", in: text), summary: Self.tag("summary", in: text),
                file: Self.tag("output-file", in: text), at: eventTime, into: &out)
            return
        }
        guard let call = Self.tag("tool-use-id", in: text) else { return }
        let task = Self.tag("task-id", in: text)
        let id = resumedBy[call] ?? (spawned.contains(call) ? call : task.flatMap(agent(forTask:)) ?? call)
        if let task, spawned.contains(id), agentFiles[id] == nil { agentFiles[id] = task }
        if finished[id] == nil {
            out.append(
                .agentProgress(
                    id: id,
                    AgentProgress(
                        tokens: Self.tag("subagent_tokens", in: text).flatMap { Int($0) },
                        tools: Self.tag("tool_uses", in: text).flatMap { Int($0) },
                        duration: Self.tag("duration_ms", in: text).flatMap { Int($0) }.map { .milliseconds($0) },
                        lastTool: nil)))
        }
        finishAgent(id, status: Self.tag("status", in: text), result: Self.tag("result", in: text), source: .notification)
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"), let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        return String(text[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func agentStatus(_ status: String) -> AgentStatus? {
        switch status {
        case "completed", "success", "done": .completed
        case "failed", "error", "errored": .failed
        case "killed", "stopped", "cancelled", "canceled", "interrupted": .stopped
        default: nil
        }
    }

    func cronFired(_ entry: JSONValue) {
        let content = entry["message"]?["content"]
        guard let prompt = content?.string ?? Self.promptText(content) else { return }
        commands.fired(prompt: prompt, at: Self.date(entry["timestamp"]) ?? eventTime, into: &out)
    }

    func stopRequested(_ id: String) { commands.stopRequested(id) }

    func stopRefused(_ id: String) { commands.stopRefused(id) }

    func commandGone(_ id: String) { commands.gone(id, at: .now, into: &out) }

    func interruptRequested() { commands.interrupting = true }

    package func relaunched() {
        for id in pendingQueued { out.append(.queuedMessage(id: id, .dropped)) }
        pendingQueued.removeAll()
        deliveredQueued.removeAll()
        commands.endAll(at: .now, into: &out)
    }

    func cliExited(observed: Set<String>) {
        for (id, _) in unfinishedAgents() where !observed.contains(id) {
            agentEnded(id, .stopped, source: .cliExited)
            finished[id] = true
        }
    }

    func cliExitRead(agents: Set<String>) {
        commands.endAll(of: agents, at: .now, into: &out)
    }

    func accountStopped(observed: Set<String>) {
        for (id, _) in unfinishedAgents() where !observed.contains(id) {
            agentEnded(id, .stopped, source: .accountSwitch)
            finished[id] = true
        }
        pending.removeAll()
        pendingQueued.removeAll()
        deliveredQueued.removeAll()
        turn = nil
        turnItems = []
        turnAgents = []
        block = nil
        commands.endAll(at: .now, preserving: observed, state: .stopped(by: .user), into: &out)
        out.append(.exited(status: 0))
    }

    package static func questions(_ input: JSONValue) -> [Approval.Question] {
        (input["questions"]?.array ?? []).map { q in
            let text = q["question"]?.string ?? ""
            return Approval.Question(
                id: text, text: text, header: q["header"]?.string ?? "", options: ToolText.options(q["options"]),
                multiple: q["multiSelect"]?.bool ?? false)
        }
    }

    private func approval(_ r: PermissionRequest) -> Approval {
        let agent = r.toolUseId.flatMap { toolAgent[$0] } ?? .main
        if r.toolName == "ExitPlanMode" {
            return Approval(
                id: r.id, title: "Ready to code?", detail: nil, body: nil, canAlwaysAllow: false,
                questions: [], plan: r.input["plan"]?.string ?? "", agent: agent)
        }
        if r.isQuestion {
            return Approval(
                id: r.id, title: "", detail: nil, body: nil, canAlwaysAllow: false, questions: Self.questions(r.input), agent: agent)
        }
        var ask = Approval(
            id: r.id, title: "Allow \(r.toolName)?", detail: r.description,
            body: Self.summary(of: r.input, in: folder), canAlwaysAllow: !r.suggestions.isEmpty,
            questions: [], changes: Self.proposedChange(r.toolName, r.input, line: r.editLine).map { [$0] } ?? [], agent: agent)
        if r.personOnly {
            let deletes = r.decisionReasonType == "hook" ? HelperFileGuard.line(fromReason: r.decisionReason) : nil
            let rule = deletes == nil ? Self.alwaysRule(r, in: folder) : nil
            let keepable = rule != nil
            ask = Approval(
                id: r.id, title: deletes ?? Self.autoStopTitle(r), detail: r.description, body: Self.summary(of: r.input, in: folder), canAlwaysAllow: keepable,
                questions: [], changes: Self.proposedChange(r.toolName, r.input, line: r.editLine).map { [$0] } ?? [], agent: agent)
            ask.autoStop = true
            ask.alwaysRule = rule
            ask.command = r.input["command"]?.string
            ask.cwd = folder.path
            ask.fileGuard = deletes != nil
        }
        if r.toolName == "Bash", ask.command == nil {
            ask.command = r.input["command"]?.string
            ask.cwd = folder.path
        }
        ask.signIn = r.toolName.hasPrefix("mcp__") && r.toolName.hasSuffix("__authenticate")
        ask.tool = r.toolName
        return ask
    }

    static func alwaysRule(_ r: PermissionRequest, in folder: URL) -> String? {
        guard r.toolName == "Bash", r.raw["suppress_always_allow_rule"]?.bool != true, let command = r.input["command"]?.string else { return nil }
        let suggested = r.suggestions.filter { $0["type"]?.string == "addRules" && $0["behavior"]?.string == "allow" }
            .flatMap { $0["rules"]?.array ?? [] }.filter { $0["toolName"]?.string == "Bash" }.compactMap { $0["ruleContent"]?.string }
        return KoreAlwaysRule.rule(for: command, cwd: folder.path, suggested: suggested)
    }

    static func autoStopTitle(_ r: PermissionRequest) -> String {
        let what = r.input["command"]?.string ?? r.input["file_path"]?.string ?? r.toolName
        let reason = (r.decisionReason ?? "").replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        let line = ClaudeAutoStops.oneLine(reason.split(whereSeparator: \.isNewline).first.map(String.init) ?? "", max: 80)
        return "Auto asks: \(ClaudeAutoStops.oneLine(what, max: 120))" + (line.isEmpty ? "" : " (\(line))")
    }

    package static func proposedChange(_ tool: String, _ input: JSONValue, line: Int? = nil) -> FileChange? {
        guard let path = input["file_path"]?.string else { return nil }
        switch tool {
        case "Write":
            let content = input["content"]?.string ?? ""
            return FileChange(claudeToolResult: ["type": "create", "filePath": .string(path), "content": .string(content), "structuredPatch": []])
        case "Edit":
            guard let old = input["old_string"]?.string, let new = input["new_string"]?.string else { return nil }
            let start = line ?? 1
            let removed = old.isEmpty ? [] : old.components(separatedBy: "\n").map { "-" + $0 }
            let added = new.isEmpty ? [] : new.components(separatedBy: "\n").map { "+" + $0 }
            let hunk: JSONValue = [
                "oldStart": .number(Double(start)), "oldLines": .number(Double(removed.count)), "newStart": .number(Double(start)),
                "newLines": .number(Double(added.count)), "lines": .array((removed + added).map(JSONValue.string)),
            ]
            return FileChange(claudeToolResult: ["filePath": .string(path), "structuredPatch": [hunk]])
        default:
            return nil
        }
    }

    func agentEntries(_ entries: [JSONValue], agent id: String, skippingPrompt: Bool, live: Bool) -> [ChatEvent] {
        let pending = out
        out = []
        reading = true
        deduplicating = live
        defer {
            out = pending
            reading = false
            deduplicating = true
        }
        for (index, entry) in entries.enumerated() {
            if skippingPrompt && index == 0 && entry["type"]?.string == "user" { continue }
            switch ClaudeEvent(message: entry) {
            case .assistant(_, let blocks, _, _): assistant(blocks, agent: .sub(id))
            case .user(let blocks, _, let result): toolResults(blocks, result, agent: .sub(id))
            default: break
            }
        }
        return out
    }

    static func request(_ id: String?, _ usage: JSONValue, model: String?, agent: String?) -> RequestUsage? {
        guard let id, !id.isEmpty else { return nil }
        let cache = usage["cache_creation"]
        let written = usage["cache_creation_input_tokens"]?.int ?? 0
        let hour = cache?["ephemeral_1h_input_tokens"]?.int ?? 0
        let request = RequestUsage(
            id: id, at: .now, model: model, agent: agent, input: usage["input_tokens"]?.int ?? 0, output: usage["output_tokens"]?.int ?? 0,
            cacheRead: usage["cache_read_input_tokens"]?.int ?? 0, cacheWrite5m: cache?["ephemeral_5m_input_tokens"]?.int ?? max(written - hour, 0),
            cacheWrite1h: hour)
        return request.input + request.output + request.cacheRead + request.cacheWrite5m + request.cacheWrite1h > 0 ? request : nil
    }

    private func context(_ usage: JSONValue) {
        let used = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
            .compactMap { usage[$0]?.int }.reduce(0, +)
        guard used > 0 else { return }
        contextUsed = used
        if !replaying { reportContext(used, at: .now) }
    }

    func contextReported(_ json: JSONValue) {
        guard let used = json["totalTokens"]?.int else { return }
        if let threshold = json["autoCompactThreshold"]?.int {
            contextWindow = threshold
        } else if let window = json["maxTokens"]?.int {
            contextWindow = Self.effectiveWindow(window, maxOutput: 0)
        }
        autoCompacts = json["isAutoCompactEnabled"]?.bool ?? autoCompacts
        contextUsed = used
        reportContext(used, at: .now)
    }

    package static func preTokens(_ boundary: JSONValue) -> Int? {
        boundary["compact_metadata"]?["pre_tokens"]?.int ?? boundary["compactMetadata"]?["preTokens"]?.int
    }

    static func autoCompacted(_ boundary: JSONValue) -> Bool? {
        (boundary["compact_metadata"]?["trigger"] ?? boundary["compactMetadata"]?["trigger"])?.string.map { $0 == "auto" }
    }

    package static func effectiveWindow(_ window: Int, maxOutput: Int) -> Int {
        window - min(maxOutput > 0 ? maxOutput : 20_000, 20_000) - 13_000
    }

    private func reportContext(_ used: Int, at date: Date) {
        let usage = ContextUsage(used: used, window: contextWindow, autoCompacts: autoCompacts, at: date)
        if let last = reportedContext, last.used == usage.used, last.window == usage.window, last.autoCompacts == usage.autoCompacts {
            return
        }
        reportedContext = usage
        out.append(.contextUsage(usage))
    }

    func requestMode(_ id: String) { requestedMode = id }

    // A relaunched Claude reports its mode only with the next turn.
    func modeLaunched(_ id: String) {
        requestedMode = nil
        setMode(id, .user, at: .now)
    }

    func modeRefused() {
        guard let asked = requestedMode else { return }
        requestedMode = nil
        guard let mode else { return }
        out.append(.modeChanged(ModeChange(mode: mode, previous: asked, source: .refused, at: .now)))
    }

    private func modeReported(_ reported: String) {
        let source: ModeSource
        if let asked = requestedMode, asked == reported {
            source = .user
            requestedMode = nil
        } else if let call = modeCall {
            source = .agent(call.tool == "EnterPlanMode" ? .enteredPlanMode : .planApproved, call.agent)
            modeCall = nil
        } else {
            source = .agent(.other, .main)
        }
        setMode(reported, source, at: .now)
    }

    private func setMode(_ new: String, _ source: ModeSource, at date: Date) {
        guard !new.isEmpty, new != mode else { return }
        let previous = mode
        mode = new
        out.append(.modeChanged(ModeChange(mode: new, previous: previous, source: previous == nil ? .session : source, at: date)))
    }

    package struct Carried: Sendable {
        package var mode: String?
        var toolAgent: [String: AgentID]
        var agentInputs: [String: JSONValue]
        var taskTool: [String: String]
        package var spawned: Set<String>
        package var background: Set<String>
        package var finished: [String: Bool]
        var agentFiles: [String: String]
        var resumedBy: [String: String]
        package var contextUsed: Int?
    }

    package struct Replayed: Sendable {
        package let events: [ChatEvent]
        package let carried: Carried
    }

    package static func replayed(_ messages: [JSONValue], folder: URL, sessionId: String?) async -> Replayed {
        await Task.detached(priority: .userInitiated) {
            let translator = ClaudeTranslator(folder: folder, sessionId: sessionId)
            translator.recordedChanges = TurnChangeLog.lookup(folder: folder)
            let events = translator.replay(messages)
            return Replayed(events: events, carried: translator.carried)
        }.value
    }

    package static func agentHistory(_ entries: [JSONValue], agent id: String, folder: URL) async -> [ChatEvent] {
        await Task.detached(priority: .userInitiated) {
            ClaudeTranslator(folder: folder, sessionId: nil).agentEntries(entries, agent: id, skippingPrompt: true, live: false)
        }.value
    }

    private var carried: Carried {
        Carried(
            mode: mode, toolAgent: toolAgent, agentInputs: agentInputs, taskTool: taskTool, spawned: spawned,
            background: background, finished: finished, agentFiles: agentFiles, resumedBy: resumedBy, contextUsed: contextUsed)
    }

    package func adopt(_ replayed: Carried, history: Bool = false) {
        agentFiles.merge(replayed.agentFiles) { live, _ in live }
        guard !history else { return }
        mode = replayed.mode ?? mode
        contextUsed = replayed.contextUsed ?? contextUsed
        if let used = replayed.contextUsed { reportedContext = ContextUsage(used: used, window: nil, autoCompacts: nil, at: .now) }
        toolAgent.merge(replayed.toolAgent) { live, _ in live }
        agentInputs.merge(replayed.agentInputs) { live, _ in live }
        taskTool.merge(replayed.taskTool) { live, _ in live }
        spawned.formUnion(replayed.spawned)
        background.formUnion(replayed.background)
        finished.merge(replayed.finished) { live, _ in live }
        resumedBy.merge(replayed.resumedBy) { live, _ in live }
    }

    // Prompts Claude writes itself (notifications, peer messages) record the launch mode, not a user's pick.
    static func promptMode(_ message: JSONValue) -> String? {
        guard message["type"]?.string == "user", let mode = message["permissionMode"]?.string else { return nil }
        if let origin = message["origin"]?["kind"]?.string { return origin == "human" ? mode : nil }
        if message["isMeta"]?.bool == true { return nil }
        if message["message"]?["content"]?.string?.hasPrefix("<task-notification>") == true { return nil }
        return mode
    }

    package func replay(_ messages: [JSONValue]) -> [ChatEvent] {
        replaying = true
        defer {
            replaying = false
            modeCalls = [:]
        }
        var nextPromptMode = [String?](repeating: nil, count: messages.count)
        var upcoming: String?
        for index in messages.indices.reversed() {
            nextPromptMode[index] = upcoming
            if let mode = Self.promptMode(messages[index]) { upcoming = mode }
        }
        var lastAnswer: Date?
        var stopped = false
        func close() {
            guard turn != nil else { return }
            finishTurn(
                stopped ? .interrupted : .completed,
                duration: lastAnswer.map { .seconds(max(0, $0.timeIntervalSince(turnStart))) })
            lastAnswer = nil
            stopped = false
        }
        for (index, message) in messages.enumerated() {
            let time = Self.date(message["timestamp"]) ?? .now
            replayTime = time
            replayExitMode = nextPromptMode[index]
            if let prompted = Self.promptMode(message), prompted != mode {
                close()
                setMode(prompted, .user, at: time)
            }
            if message["type"]?.string == "attachment", message["attachment"]?["type"]?.string == "queued_command" {
                if let text = ClaudeHistory.notificationText(message) {
                    taskNotification(text: text)
                    continue
                }
                if let text = message["attachment"]?["prompt"]?.string {
                    if turn != nil {
                        let id = message["uuid"]?.string ?? ToolText.newID()
                        out.append(.messageQueued(id: id, text: text, attachments: []))
                        out.append(.queuedMessage(id: id, .inTurn(after: lastItem)))
                    } else {
                        out.append(.userMessage(text: text, attachments: [], id: message["uuid"]?.string))
                    }
                }
                continue
            }
            if let peer = PeerMessage(entry: message) {
                close()
                openTurn(.peer, at: time)
                out.append(.peerMessage(from: peer.from, text: peer.text, turn: turn, id: message["uuid"]?.string))
                continue
            }
            if ClaudeHistory.isBoundary(message) {
                close()
                out.append(.compacted(at: time, from: Self.preTokens(message), auto: Self.autoCompacted(message)))
                contextUsed = nil
                continue
            }
            if message["type"]?.string == "user", message["isCompactSummary"]?.bool == true {
                if let text = Self.promptText(message["message"]?["content"]) ?? message["message"]?["content"]?.string {
                    out.append(.compactionSummary(text))
                }
                continue
            }
            if message["type"]?.string == "user" {
                if Self.notifiesOnly(message) {
                    taskNotification(message)
                    continue
                }
                if let origin = Self.origin(message["turnOrigin"]?.string) ?? Self.notificationOrigin(message), origin != .peer {
                    close()
                    openTurn(origin, at: time)
                    if origin == .agentFinished { taskNotification(message) }
                    if origin == .schedule { cronFired(message) }
                    continue
                }
                let content = message["message"]?["content"]
                let prompt = Self.promptText(content)
                if let prompt, ClaudeHistory.stopMarkers.contains(prompt) {
                    stopped = true
                    continue
                }
                let attachments = Self.attachments(content)
                if prompt != nil || !attachments.isEmpty {
                    close()
                    openTurn(.user, at: time)
                    out.append(.userMessage(text: prompt ?? "", attachments: attachments, id: message["uuid"]?.string))
                    continue
                }
            }
            translate(ClaudeEvent(message: message))
            if message["type"]?.string == "assistant" { lastAnswer = time }
        }
        close()
        block = nil
        if let used = contextUsed { reportContext(used, at: replayTime) }
        commands.endAll(at: replayTime, into: &out)
        return take().events
    }

    private static func notificationOrigin(_ message: JSONValue) -> TurnOrigin? {
        message["origin"]?["kind"]?.string == "task-notification" ? .agentFinished : nil
    }

    private static func notifiesOnly(_ message: JSONValue) -> Bool {
        message["queueTranscriptOnly"]?.bool == true && ClaudeHistory.notificationText(message) != nil
    }

    package static func origin(_ turnOrigin: String?) -> TurnOrigin? {
        switch turnOrigin {
        case "scheduled": .schedule
        case "task_notification": .agentFinished
        case "peer": .peer
        default: nil
        }
    }

    static func sentText(_ entry: JSONValue) -> String? {
        if let peer = PeerMessage(entry: entry) { return peer.text }
        guard entry["type"]?.string == "user" else { return nil }
        let content = entry["message"]?["content"]
        return content?.string ?? content?.array?.last { $0["type"]?.string == "text" }?["text"]?.string
    }

    package static func promptText(_ content: JSONValue?) -> String? {
        let text = content?.string ?? content?.array?.last { $0["type"]?.string == "text" }?["text"]?.string
        guard let text, !text.isEmpty, !text.hasPrefix("<") else { return nil }
        return text
    }

    private static func attachments(_ content: JSONValue?) -> [SentAttachment] {
        (content?.array ?? []).compactMap { block in
            switch block["type"]?.string {
            case "image":
                let data = block["source"]?["data"]?.string.flatMap { Data(base64Encoded: $0) }
                return SentAttachment(name: "Image", kind: .image, url: nil, image: data)
            case "document":
                let isPDF = block["source"]?["media_type"]?.string == "application/pdf"
                return SentAttachment(name: block["title"]?.string ?? "Document", kind: isPDF ? .pdf : .text, url: nil, image: nil)
            default:
                return nil
            }
        }
    }

    // ISO8601DateFormatter is thread-safe once configured, so sharing it across threads is fine.
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    package static func date(_ json: JSONValue?) -> Date? { json?.string.flatMap { Timestamp.parse($0) ?? iso.date(from: $0) } }

    static let readOnlyTools: Set<String> = ["Read", "Grep", "Glob", "LS"]

    package static func toolCall(_ id: String, _ name: String, _ input: JSONValue, in folder: URL) -> ToolCall {
        let path = input["file_path"]?.string ?? input["notebook_path"]?.string
        let full: String? =
            switch name {
            case "Bash": input["command"]?.string
            case "Read":
                path.map { p in
                    guard let start = input["offset"]?.int else { return p }
                    guard let count = input["limit"]?.int else { return "\(p):\(start)" }
                    return "\(p):\(start)–\(start + count - 1)"
                }
            case "Grep", "Glob":
                input["pattern"]?.string.map { p in input["path"]?.string.map { "\(p)  in \($0)" } ?? p }
            case "Edit", "Write", "MultiEdit", "NotebookEdit": path
            case "WebFetch": input["url"]?.string
            case "WebSearch": input["query"]?.string
            default: input.pretty
            }
        return ToolCall(
            id: id, name: name, detail: summary(of: input, in: folder), input: full,
            description: input["description"]?.string, path: path, readOnly: readOnlyTools.contains(name))
    }

    package static func summary(of input: JSONValue, in folder: URL) -> String {
        if let command = input["command"]?.string { return command }
        if let questions = input["questions"]?.array {
            return questions.compactMap { $0["question"]?.string }.joined(separator: " · ")
        }
        if let path = input["file_path"]?.string ?? input["notebook_path"]?.string ?? input["path"]?.string {
            return ToolText.relative(path, in: folder)
        }
        for key in ["pattern", "url", "query", "description", "prompt"] {
            if let value = input[key]?.string { return value }
        }
        return String(input.compact.prefix(160))
    }

    static let stoppedCall = "The user doesn't want to proceed with this tool use."

    package static let deniedCall = "The user denied this tool call."

    package static func text(of content: JSONValue) -> String {
        if let s = content.string { return s }
        return content.array?.compactMap { $0["text"]?.string }.joined(separator: "\n") ?? content.compact
    }
}
