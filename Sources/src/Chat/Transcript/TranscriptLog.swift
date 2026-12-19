import Foundation
import KoreCore

@MainActor
package protocol TranscriptLogView: AnyObject {
    func changed(at index: Int?)
    func mark(_ index: Int?)
    func rebuild()
    func invalidateAll()
    func countHidden()
    func announceFold(_ turn: String)
    func sending(_ on: Bool, at date: Date)
    func agentsChanged()
    func replay(_ events: [ChatEvent])
    func earlierHistory(_ available: Bool)
    func chips(_ files: [SentAttachment], for entry: UUID, from earlier: UUID?)
    func dropChips(_ entry: UUID)
}

@MainActor
package final class TranscriptLog {
    package weak var view: (any TranscriptLogView)?
    package var agentShapes = 8

    package init() {}

    package struct Entry: Identifiable, Equatable {
        package enum Kind: Equatable { case user, answer, thinking, plan, tool, agent, notice, peer, divider, mode, summary }

        package let id = UUID()
        package var kind: Kind
        package var text: String
        package var toolName: String?
        package var toolId: String?
        package var input: String?
        package var summary: String?
        package var path: String?
        package var result: String? { didSet { resultScalars = nil } }
        package var resultScalars: Int?
        package var done = false
        package var isError = false
        package var attachments: [SentAttachment] = []
        package var from: String?
        package var changes: [FileChange] = []
        package var agent: AgentInfo?
        package var turn: String?
        package var startedAt: Date?
        package var duration: TimeInterval?
        package var readOnly = false
        package var stopped = false
        package var mode: ModeMark?
        package var modeLead: String?
        var modeFrom: String?
        package var warning = false
        package var inTurn = false
        package var source: String?
        package var local = false
        package var sender: MessageSender?
        var takenID: String?

        package static func == (a: Self, b: Self) -> Bool {
            a.id == b.id && a.kind == b.kind && a.text == b.text && a.result == b.result && a.done == b.done
                && a.isError == b.isError && a.stopped == b.stopped && a.toolName == b.toolName && a.from == b.from
                && a.mode == b.mode && a.modeLead == b.modeLead && a.warning == b.warning
                && a.changes == b.changes && a.agent == b.agent && a.input == b.input && a.summary == b.summary
                && a.duration == b.duration && a.sender == b.sender
        }
    }

    package struct AgentInfo: Equatable {
        package enum Status: Equatable { case running, finished, failed, stopped }
        package let id: String
        package let index: Int
        package var name: String
        package var type: String?
        package var model: String?
        package var kind: AgentKind?
        package var prompt: String?
        package var parent: String?
        package var background = false
        package var status = Status.running
        package var waiting = 0
        package var startedAt: Date
        package var duration: TimeInterval?
        package var tokens: Int?
        package var approximate = false
        package var tools = 0
        package var lastTool: String?
        package var result: String?
    }

    package enum Outcome: Equatable { case completed, interrupted, failed(String), authFailed(String), slept(String) }

    package struct Turn {
        package let id: String
        package var startedAt: Date
        package var duration: TimeInterval?
        package var finished = false
        package var outcome = Outcome.completed
        package var answerFrom: UUID?
        package var workEnded: Date?
        package var changes: [FileChange] = []
        package var open = false
        package var touched = false
        package var denied = 0
        package var liveLabel: String?
        package var startMode: String?
        package var endMode: String?
        package var after: UUID?
        package var refusal: Refusal?
    }

    package var sentAt: Date?

    package var pendingSendSince: Date?

    package var parkedAgents: [String: AgentInfo] = [:]

    package var keptLanes: Set<String> = []

    var changesRead: (turn: String, changes: [FileChange])?

    package var touchesDirty = false

    package var lastAnswerTurn: String?

    package var turnFirst: [String: UUID] = [:]

    package var refusedTurns: [String] = []

    package var pendingApprovals: [String: Bool] = [:]

    package var compactingSince: Date?

    package var connection = Connection.ok

    package var compactingAt: Int?

    package var latestTurn: String?

    package var retryDismissed: String?

    package var entries: [Entry] = []

    package var senderOf: ((_ id: String?, _ text: String, _ replayed: Bool) -> MessageSender?)?

    func sender(_ id: String?, text: String) -> MessageSender? {
        senderOf?(id, text, batching) ?? MessageSender.report(in: text)
    }

    func reportChip(_ report: MessageSender) {
        guard let item = report.item else { return }
        var entry = Entry(kind: .notice, text: item)
        entry.sender = report
        entry.turn = current
        entry.local = true
        append(entry)
    }

    func placeChips(_ chips: [ArsenalRecord.Chip]) {
        for chip in chips {
            guard let item = chip.report.item,
                !entries.contains(where: { $0.kind == .notice && $0.sender == chip.report && $0.text == item })
            else { continue }
            var at: Int?
            if let anchor = chip.anchor, let i = entries.lastIndex(where: { $0.source == anchor || $0.takenID == anchor }) {
                at = i
            } else if let turn = chip.turn, let i = entries.lastIndex(where: { $0.turn == turn }) {
                at = i
            } else if chip.anchor == nil, chip.turn == nil {
                at = -1
            }
            guard var at else { continue }
            let turn = at >= 0 ? entries[at].turn ?? turnAfter(at) : nil
            at += 1
            while at < entries.count {
                let next = entries[at]
                guard (turn != nil && next.turn == turn) || (next.kind == .notice && next.sender?.kind == .report) else { break }
                at += 1
            }
            var entry = Entry(kind: .notice, text: item)
            entry.sender = chip.report
            entry.turn = turn
            entry.local = true
            if at < entries.count { insert(entry, at: at) } else { append(entry) }
        }
    }

    private func turnAfter(_ index: Int) -> String? {
        index + 1 < entries.count ? entries[index + 1].turn : nil
    }

    package var position: [UUID: Int] = [:]

    package func index(of id: UUID) -> Int? { position[id] }

    package var turns: [String: Turn] = [:]

    package var current: String?

    package var liveTurn: String?

    package var liveSendSince: Date?

    package var blocks: [String: UUID] = [:]

    package var tools: [String: UUID] = [:]

    package var lanes: [String: [Entry]] = [:]

    package var laneTools: [String: (agent: String, index: Int)] = [:]

    package var agentCards: [String: UUID] = [:]

    package var batching = false

    package var providerName = "The CLI"

    package var laneAgents: [String: (parent: String, entry: UUID)] = [:]

    package var agentOrder: [String] = []

    package var loadedAgents: Set<String> = []

    package var loadingHistory = false

    var askedBy: [String: String] = [:]

    package var workedBefore: TimeInterval = 0

    private(set) var endedUnseen = false

    package var turnIsOpen: Bool { current.map { turns[$0]?.finished == false } ?? false }

    package func endUnfinishedAgents(from first: Int = 0) {
        for id in agentOrder[min(first, agentOrder.count)...] where agent(id)?.status == .running {
            updateAgent(id) { $0.status = .stopped }
            stopLane(id)
        }
    }

    package func compacting(_ on: Bool, at point: Int? = nil) {
        guard (compactingSince != nil) != on else { return }
        compactingSince = on ? Date() : nil
        compactingAt = on ? point : nil
        changed(turn: turnShowsSpinner ? current : nil)
    }

    package var connectionWord: String? { connection.word }

    package var workRunning: Bool {
        guard let current else { return false }
        return entries.suffix(400).contains { $0.turn == current && (($0.kind == .tool && !$0.done) || $0.agent?.status == .running) }
    }

    package func connected(_ state: Connection) {
        guard state != connection else { return }
        connection = state
        changed(turn: turnShowsSpinner ? current : nil)
    }

    package var turnShowsSpinner: Bool { turnIsOpen && current.flatMap { turnFirst[$0] } != nil }

    package func compacted(at date: Date, auto: Bool? = nil) {
        let cause =
            if let point = compactingAt { "Compacted at \(point)%" }
            else { auto == true ? "Compacted automatically" : "Conversation compacted" }
        compacting(false)
        append(Entry(kind: .divider, text: cause + " · " + Self.time.string(from: date)))
    }

    package func compactionFailed(_ reason: String) {
        compacting(false)
        notice("Couldn't compact: " + (reason.split(whereSeparator: \.isNewline).first.map(String.init) ?? reason), isError: true)
    }

    package func compactionSummary(_ text: String, title: String? = nil) {
        var entry = Entry(kind: .summary, text: text)
        entry.result = title
        append(entry)
    }

    package func forkedFrom(_ title: String) {
        var entry = Entry(kind: .divider, text: "Forked from \u{201C}\(title)\u{201D}", source: Self.forkSource)
        entry.local = true
        append(entry)
    }

    package func continued(_ text: String, help: String) {
        var entry = Entry(kind: .divider, text: text, source: Self.forkSource)
        entry.result = help
        append(entry)
    }

    package func carriedFrom(_ text: String, help: String) {
        var entry = Entry(kind: .divider, text: text)
        entry.result = help
        append(entry)
    }

    package static let forkSource = "fork"

    package static let compactionRow = "compaction"

    package static let time: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    package func turnStarted(_ id: String, at date: Date = Date()) {
        if !batching {
            if let current, current != id { mark(turnIndex(current)) }
            if let latestTurn, latestTurn != id { mark(turnIndex(latestTurn)) }
            liveTurn = id
            liveSendSince = pendingSendSince
            sending(false)
        }
        turns[id] = Turn(id: id, startedAt: date, startMode: effectiveMode, after: entries.last?.id)
        current = id
        latestTurn = id
        touchesDirty = true
        changed(at: entries.count - 1)
    }

    package func finalAnswer(block: String) {
        guard let entry = blocks[block], let turn = entries[position[entry]!].turn, turns[turn]?.answerFrom == nil
        else { return }
        turns[turn]?.answerFrom = entry
        turns[turn]?.workEnded = Date()
        announceFold(turn)
        changed(turn: turn)
    }

    package func turnFinished(_ id: String?, _ outcome: Outcome, duration: TimeInterval? = nil, at date: Date = Date(), preserving observed: Set<String> = []) {
        if !batching {
            connection = .ok
            sending(false)
        }
        endedUnseen = (id ?? current).flatMap { turns[$0] } == nil
        guard let id = id ?? current, var turn = turns[id] else { return }
        endThinking()
        if !batching {
            settleAll()
            pendingApprovals.removeAll()
        }
        // After a stop Codex sends nothing more for open calls or agents; they must be closed here.
        let interrupted = outcome == .interrupted
        let abandoned = outcome != .completed
        var answered = false
        var i = max(turnIndex(id) ?? entries.count, 0) - 1
        while true {
            i += 1
            guard i < entries.count else { break }
            guard entries[i].turn == id else { continue }
            switch entries[i].kind {
            case .answer:
                entries[i].done = true
                answered = true
            case .tool where abandoned && !entries[i].done:
                entries[i].done = true
                entries[i].stopped = true
            case .agent where interrupted && entries[i].agent?.status == .running
                && entries[i].agent.map({ !observed.contains($0.id) }) == true:
                entries[i].agent?.status = .stopped
                if !batching, entries[i].agent?.duration == nil, let start = entries[i].agent?.startedAt {
                    entries[i].agent?.duration = date.timeIntervalSince(start)
                }
                if let agent = entries[i].agent?.id { stopLane(agent, at: batching ? nil : date, preserving: observed) }
            default:
                break
            }
        }
        turn.finished = true
        turn.outcome = batching && outcome != .interrupted ? .completed : outcome
        turn.duration = duration ?? (batching ? nil : date.timeIntervalSince(turn.startedAt))
        let hadAnswer = turn.answerFrom != nil
        turns[id] = turn
        if answered, lastAnswerTurn != id {
            if let old = lastAnswerTurn { mark(turnIndex(old)) }
            lastAnswerTurn = id
        }
        if current == id { current = nil }
        if liveTurn == id { (liveTurn, liveSendSince) = (nil, nil) }
        if !turnIsOpen, let held = heldModeChange {
            heldModeChange = nil
            userChanged(from: held.from, to: held.to)
        }
        workedBefore += turn.duration ?? 0
        if !hadAnswer { announceFold(id) }
        switch turn.outcome {
        case .authFailed, .slept, .failed: if turnFirst[id] == nil { refusedTurns.append(id) }
        case .completed, .interrupted: break
        }
        changed(turn: id)
    }

    package func turnChanges(_ id: String, _ changes: [FileChange]) {
        turns[id]?.changes = changes
        touchesDirty = true
        changed(turn: id)
    }

    package func changes(ofTurn id: String) -> [FileChange] {
        guard let turn = turns[id] else { return changesRead?.turn == id ? changesRead?.changes ?? [] : [] }
        changesRead = (id, turn.changes)
        return turn.changes
    }

    package var latestTurnSlept: Bool {
        guard let id = latestTurn, let turn = turns[id], case .slept = turn.outcome else { return false }
        return true
    }

    // Claude prepends a line of its own to a sub-agent's report; the report is the rest.
    static func handBack(_ output: String) -> String {
        guard output.hasPrefix("[Subagent hand-back]"), let newline = output.firstIndex(of: "\n") else { return output }
        return String(output[output.index(after: newline)...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package func agentAsked(_ approval: String, agent: String) {
        askedBy[approval] = agent
        updateAgent(agent) { $0.waiting += 1 }
    }

    package func approvalAsked(_ approval: String, question: Bool) {
        pendingApprovals[approval] = question
        changed(turn: current)
    }

    package func approvalSettled(_ approval: String) {
        if pendingApprovals.removeValue(forKey: approval) != nil { changed(turn: current) }
        guard let agent = askedBy.removeValue(forKey: approval) else { return }
        updateAgent(agent) { $0.waiting = max(0, $0.waiting - 1) }
    }

    func settleAll() {
        for approval in Array(askedBy.keys) { approvalSettled(approval) }
    }

    package var workedFor: TimeInterval {
        let running = current.flatMap { turns[$0] }.map { Date().timeIntervalSince($0.startedAt) } ?? 0
        return workedBefore + running
    }

    package func agentID(forCard key: String) -> String? {
        guard let id = UUID(uuidString: key) else { return nil }
        if let i = position[id], let agent = entries[i].agent { return agent.id }
        return laneAgents.first { $0.value.entry == id }?.key
    }

    package func keepLane(of id: String) { keptLanes.insert(id) }

    package func needsHistory(_ id: String) -> Bool {
        guard let info = agent(id), info.status != .running, !loadedAgents.contains(id) else { return false }
        return (lanes[id] ?? []).isEmpty
    }

    package func lane(_ id: String) -> [Entry] { lanes[id] ?? [] }

    package func agent(_ id: String) -> AgentInfo? {
        if let card = agentCards[id], let i = position[card] { return entries[i].agent }
        if let (parent, card) = laneAgents[id], let found = lanes[parent]?.first(where: { $0.id == card })?.agent { return found }
        return parkedAgents[id]
    }

    package func user(_ text: String, attachments: [SentAttachment], source: String? = nil, chipsFrom earlier: UUID? = nil) {
        if let latestTurn { retryDismissed = latestTurn; mark(turnIndex(latestTurn)) }
        if !batching { sentAt = Date() }
        var entry = Entry(kind: .user, text: text, attachments: attachments)
        entry.source = source
        entry.sender = sender(source, text: text)
        if !attachments.isEmpty { view?.chips(attachments, for: entry.id, from: earlier) }
        append(entry)
        if !batching { rebuild() }
    }

    package func peer(from: String, text: String, turn: String?, source: String? = nil) {
        var entry = Entry(kind: .peer, text: text, from: from)
        entry.turn = turn
        entry.source = source
        if let turn, let first = entries.firstIndex(where: { $0.turn == turn }) {
            insert(entry, at: first)
        } else {
            append(entry)
        }
    }

    package enum TextKind { case answer, thinking, plan }

    package func text(_ block: String, _ kind: TextKind, _ text: String, agent: String? = nil) {
        let kind: Entry.Kind = switch kind {
        case .answer: .answer
        case .thinking: .thinking
        case .plan: .plan
        }
        if let agent {
            laneText(agent: agent, block: block, kind: kind, text: text)
            return
        }
        if let id = blocks[block], let i = position[id] {
            entries[i].text += text
            changed(at: i)
        } else {
            endThinking()
            endAnswer()
            var entry = Entry(kind: kind, text: text)
            entry.turn = current
            if kind == .thinking { entry.startedAt = Date() }
            blocks[block] = entry.id
            append(entry)
        }
    }

    package func toolStarted(
        id: String, name: String, detail: String, input: String? = nil, summary: String? = nil, path: String? = nil,
        readOnly: Bool = false, agent: String? = nil
    ) {
        var entry = Entry(kind: .tool, text: detail, toolName: name, toolId: id)
        entry.readOnly = readOnly
        entry.input = input == detail ? nil : input
        entry.summary = summary
        entry.path = path
        if agent == nil {
            endThinking()
            endAnswer()
        }
        if let agent {
            laneAppend(agent: agent, entry)
            laneTools[id] = (agent, lanes[agent]!.count - 1)
            if !loadingHistory, let card = agentCards[agent], let i = position[card], entries[i].agent != nil {
                entries[i].agent!.tools += 1
                entries[i].agent!.lastTool = name
            }
            touchesDirty = true
            changed(at: cardIndex(agent))
            return
        }
        entry.turn = current
        tools[id] = entry.id
        append(entry)
    }

    package static let streamedKept = 256 * 1024
    static let streamedCut = "… (earlier output cut)\n"

    static func kept(_ output: String) -> String {
        output.utf8.count > streamedKept * 2 ? streamedCut + OutputTail.tail(output, bytes: streamedKept) : output
    }

    package func toolOutput(id: String, _ text: String) {
        update(tool: id, files: false) { entry in
            let known = entry.result.map { entry.resultScalars ?? $0.unicodeScalars.count } ?? 0
            if entry.result == nil { entry.result = text } else { entry.result!.append(text) }
            if entry.result!.utf8.count > Self.streamedKept * 2 {
                entry.result = Self.streamedCut + OutputTail.tail(entry.result!, bytes: Self.streamedKept)
                entry.resultScalars = entry.result!.unicodeScalars.count
            } else {
                entry.resultScalars = known + text.unicodeScalars.count
            }
        }
    }

    package func toolFinished(id: String, output: String?, isError: Bool) {
        if let card = tools[id], let i = position[card], entries[i].agent != nil {
            if entries[i].agent!.result == nil, let output { entries[i].agent!.result = Self.handBack(output) }
            changed(at: i)
            return
        }
        update(tool: id) {
            if let output { $0.result = Self.kept(output) }
            $0.done = true
            $0.isError = isError
        }
    }

    func stopLane(_ agent: String, at date: Date? = nil, preserving observed: Set<String> = []) {
        guard var lane = lanes[agent] else { return }
        for i in lane.indices {
            if lane[i].kind == .tool, !lane[i].done {
                lane[i].done = true
                lane[i].stopped = true
            }
            if lane[i].agent?.status == .running, lane[i].agent.map({ !observed.contains($0.id) }) == true {
                lane[i].agent?.status = .stopped
                if let date, lane[i].agent?.duration == nil, let start = lane[i].agent?.startedAt {
                    lane[i].agent?.duration = date.timeIntervalSince(start)
                }
                if let child = lane[i].agent?.id { stopLane(child, at: date, preserving: observed) }
            }
        }
        lanes[agent] = lane
        agentsChanged()
    }

    package func toolStopped(id: String) {
        update(tool: id) {
            $0.done = true
            $0.isError = false
            $0.stopped = true
        }
    }

    package func fileChanged(tool id: String, _ changes: [FileChange]) {
        update(tool: id) { $0.changes = changes }
    }

    package var queued: [(id: String, entry: Entry)] = []

    package func messageQueued(id: String, text: String, attachments: [SentAttachment]) {
        var entry = Entry(kind: .user, text: text, attachments: attachments)
        entry.sender = sender(id, text: text)
        if !attachments.isEmpty { view?.chips(attachments, for: entry.id, from: nil) }
        queued.append((id, entry))
        changed(at: entries.count - 1)
    }

    package func queuedMessage(id: String, _ delivery: QueuedDelivery) {
        guard let i = queued.firstIndex(where: { $0.id == id }) else { return }
        var entry = queued.remove(at: i).entry
        switch delivery {
        case .inTurn(let after):
            entry.inTurn = true
            entry.turn = current
            entry.takenID = id
            if entry.sender == nil { entry.sender = sender(id, text: entry.text) }
            let anchor = after.flatMap { tools[$0] ?? blocks[$0] }.flatMap { position[$0] }
            var at = anchor.map { $0 + 1 } ?? entries.count
            while at < entries.count, entries[at].kind == .user, entries[at].inTurn, entries[at].turn == current { at += 1 }
            if at < entries.count { insert(entry, at: at) } else { append(entry) }
        case .nextTurn:
            user(entry.text, attachments: entry.attachments, source: id, chipsFrom: entry.id)
            if let sender = entry.sender, let last = entries.indices.last, entries[last].sender == nil {
                entries[last].sender = sender
                changed(at: last)
            }
        case .dropped:
            if !entry.attachments.isEmpty { view?.dropChips(entry.id) }
            changed(at: entries.count - 1)
        }
    }

    package var provider: ProviderDescriptor?

    package var permissionsMode: String?

    package var planOn = false

    var heldModeChange: (from: String, to: String)?

    var effectiveMode: String? { planOn ? provider?.planToggle?.id ?? permissionsMode : permissionsMode }

    package func option(_ id: String) -> ModeOption? {
        provider?.modes.first { $0.id == id } ?? provider?.planToggle.flatMap { $0.id == id ? $0 : nil }
    }

    package func modeChanged(_ change: ModeChange) {
        let before = effectiveMode
        permissionsMode = change.mode
        if change.source == .refused {
            if let asked = change.previous { refused(asked: asked, kept: change.mode) }
            return
        }
        if change.previous == nil || change.source == .session, let current, turns[current]?.startMode == nil {
            turns[current]?.startMode = effectiveMode
        }
        guard change.previous != nil else { return }
        marked(change.source, from: before ?? change.previous, to: effectiveMode)
    }

    package func planModeChanged(_ change: PlanModeChange) {
        let before = effectiveMode
        planOn = change.on
        guard change.source != .refused else { return }
        marked(change.source, from: before, to: effectiveMode)
    }

    package func marked(_ source: ModeSource, from: String?, to: String?) {
        guard let to, from != to else { return }
        switch source {
        case .session, .refused:
            break
        case .user:
            if let from { userChanged(from: from, to: to) }
        case .agent(let cause, let agent):
            agentChanged(cause, from: from, to: to, agent: agent)
        }
    }

    func userChanged(from: String, to: String) {
        if turnIsOpen {
            let start = heldModeChange?.from ?? from
            heldModeChange = start == to ? nil : (start, to)
            return
        }
        guard let option = option(to) else { return }
        if let last = entries.indices.last, entries[last].kind == .mode, entries[last].modeLead == nil {
            if entries[last].modeFrom == to {
                position[entries[last].id] = nil
                entries.removeLast()
                changed(at: entries.count)
            } else {
                entries[last].mode = ModeMark(option)
                entries[last].text = option.label
                changed(at: last)
            }
            return
        }
        var entry = Entry(kind: .mode, text: option.label)
        entry.mode = ModeMark(option)
        entry.modeFrom = from
        append(entry)
    }

    func agentChanged(_ cause: ModeCause, from: String?, to: String, agent: AgentID) {
        let (lead, shown): (String, String) =
            switch cause {
            case .enteredPlanMode: ("Entered", to)
            case .planApproved: ("Plan approved ·", to)
            case .other: option(to)?.rung == nil && from != nil ? ("Left", from!) : ("Entered", to)
            }
        guard let option = option(shown) else { return }
        var entry = Entry(kind: .mode, text: "\(lead) \(option.label)")
        entry.mode = ModeMark(option)
        entry.modeLead = lead
        if let sub = agent.sub {
            laneAppend(agent: sub, entry)
            changed(at: cardIndex(sub))
            return
        }
        entry.turn = current
        if let current { turns[current]?.endMode = to }
        append(entry)
    }

    package func refused(asked: String, kept: String) {
        guard let asked = option(asked), let kept = option(kept) else { return }
        var entry = Entry(kind: .notice, text: "Couldn't switch to \(asked.label) · staying on \(kept.label)")
        entry.warning = true
        entry.local = !batching
        entry.turn = current
        append(entry)
    }

    package func notice(_ text: String, isError: Bool) {
        var entry = Entry(kind: .notice, text: text, isError: isError)
        entry.turn = current
        entry.local = !batching
        append(entry)
    }

    package func freeAgentIndex() -> Int {
        let base = agentCards.count + laneAgents.count + parkedAgents.count
        let count = agentShapes
        let live = Set(agentOrder.compactMap { agent($0) }.filter { $0.status == .running }.map { $0.index % count })
        let step = (0..<count).first { !live.contains((base + $0) % count) } ?? 0
        return base + step
    }

    package func agentSpawned(
        id: String, name: String, type: String?, model: String? = nil, prompt: String? = nil, background: Bool = false,
        tool: String?, parent: String? = nil, kind: AgentKind? = nil, at date: Date = Date()
    ) {
        var entry = Entry(kind: .agent, text: name, toolId: tool)
        entry.agent = AgentInfo(
            id: id, index: freeAgentIndex(), name: name, type: type, model: model, kind: kind, prompt: prompt,
            parent: parent, background: background, startedAt: date)
        if !agentOrder.contains(id) { agentOrder.append(id) }
        lanes[id] = lanes[id] ?? []
        if let parent {
            if let tool, let (_, index) = laneTools[tool], lanes[parent]?.indices.contains(index) == true {
                lanes[parent]![index] = entry
                laneTools[tool] = nil
            } else {
                laneAppend(agent: parent, entry)
            }
            laneAgents[id] = (parent, entry.id)
            changed(at: cardIndex(parent))
            return
        }
        entry.turn = current
        agentCards[id] = entry.id
        if let tool, let existing = tools[tool], let i = position[existing] {
            entry.turn = entries[i].turn
            entries[i] = entry
            position[entry.id] = i
            position[existing] = nil
            if let turn = entry.turn, turnFirst[turn] == existing { turnFirst[turn] = entry.id }
            tools[tool] = entry.id
            touchesDirty = true
            changed(at: i)
        } else {
            append(entry)
        }
    }

    package func agentProgress(
        id: String, tokens: Int?, tools count: Int?, lastTool: String?, duration: TimeInterval?, approximate: Bool = false
    ) {
        updateAgent(id) {
            if let tokens {
                $0.tokens = tokens
                $0.approximate = approximate
            }
            if let count { $0.tools = count }
            if let lastTool { $0.lastTool = lastTool }
            if let duration { $0.duration = duration }
        }
    }

    package func agentFinished(id: String, status: AgentInfo.Status, result: String?, at date: Date = Date()) {
        // Claude background agents can report completion twice; the second carries the result.
        updateAgent(id) {
            $0.status = status
            if let result { $0.result = result }
            if $0.duration == nil, !self.batching { $0.duration = date.timeIntervalSince($0.startedAt) }
        }
    }

    package func agentResumed(id: String, at date: Date = Date()) {
        guard let info = agent(id), info.status != .running else { return }
        updateAgent(id) {
            $0.status = .running
            $0.result = nil
            if let duration = $0.duration { $0.startedAt = date.addingTimeInterval(-duration) }
            $0.duration = nil
        }
    }

    package func agentBackgrounded(id: String) {
        guard let info = agent(id), !info.background else { return }
        updateAgent(id) { $0.background = true }
    }

    package func actionDenied() {
        guard let current else { return }
        turns[current]?.denied += 1
    }

    func endAnswer() {
        guard let last = entries.indices.last, entries[last].kind == .answer, !entries[last].done else { return }
        entries[last].done = true
        mark(last)
    }

    func endThinking() {
        guard let last = entries.indices.last, entries[last].kind == .thinking, entries[last].duration == nil,
            let start = entries[last].startedAt
        else { return }
        entries[last].duration = Date().timeIntervalSince(start)
        entries[last].done = true
        mark(last)
    }

    package func refused(_ id: String, _ refusal: Refusal) { turns[id]?.refusal = refusal }

    package func prompt(of turn: String) -> String? {
        guard let first = entries.firstIndex(where: { $0.turn == turn }) ?? turns[turn]?.after.flatMap({ after in
            entries.firstIndex { $0.id == after }.map { $0 + 1 }
        }) else { return nil }
        return entries[..<min(first, entries.count)].last { $0.kind == .user }?.text
    }

    package var retryableTurn: String? {
        guard !turnIsOpen, pendingSendSince == nil, let latestTurn, latestTurn != retryDismissed,
              let turn = turns[latestTurn], turn.finished else { return nil }
        switch turn.outcome {
        case .interrupted, .failed: return latestTurn
        case .completed, .authFailed, .slept: return nil
        }
    }

    package func changed(turn id: String?) {
        changed(at: turnIndex(id))
    }

    package func turnIndex(_ id: String?) -> Int? {
        guard let id else { return entries.indices.last }
        return turnFirst[id].flatMap { position[$0] } ?? (current == id ? entries.indices.last : nil)
    }

    package func cardIndex(_ agent: String) -> Int? {
        var id = agent
        while true {
            if let card = agentCards[id], let i = position[card] { return i }
            guard let parent = laneAgents[id]?.parent else { return nil }
            id = parent
        }
    }

    package func append(_ entry: Entry) {
        position[entry.id] = entries.count
        entries.append(entry)
        if let turn = entry.turn, turnFirst[turn] == nil { turnFirst[turn] = entry.id }
        changed(at: entries.count - 1)
    }

    package func insert(_ entry: Entry, at index: Int) {
        entries.insert(entry, at: index)
        for i in index..<entries.count { position[entries[i].id] = i }
        if let turn = entry.turn, turnFirst[turn].flatMap({ position[$0] }).map({ index <= $0 }) ?? true {
            turnFirst[turn] = entry.id
        }
        invalidateAll()
        countHidden()
        changed()
    }

    package func update(tool id: String, files: Bool = true, _ change: (inout Entry) -> Void) {
        let at: Int?
        if let (agent, index) = laneTools[id] {
            if lanes[agent]?.indices.contains(index) == true { change(&lanes[agent]![index]) }
            agentsChanged()
            at = cardIndex(agent)
        } else if let entry = tools[id], let i = position[entry] {
            change(&entries[i])
            at = i
        } else {
            return
        }
        if files { touchesDirty = true }
        changed(at: at)
    }

    func updateAgent(_ id: String, _ change: (inout AgentInfo) -> Void) {
        agentsChanged()
        if let card = agentCards[id], let i = position[card], entries[i].agent != nil {
            change(&entries[i].agent!)
            changed(at: i)
            return
        } else if let (parent, card) = laneAgents[id], let i = lanes[parent]?.firstIndex(where: { $0.id == card }),
            lanes[parent]![i].agent != nil
        {
            change(&lanes[parent]![i].agent!)
        } else if parkedAgents[id] != nil {
            change(&parkedAgents[id]!)
        } else {
            return
        }
        changed(at: cardIndex(id))
    }

    func laneAppend(agent: String, _ entry: Entry) {
        lanes[agent, default: []].append(entry)
        agentsChanged()
        touchesDirty = true
    }

    func laneText(agent: String, block: String, kind: Entry.Kind, text: String) {
        let key = "\(agent)/\(block)"
        if let id = blocks[key], let i = lanes[agent]?.firstIndex(where: { $0.id == id }) {
            lanes[agent]![i].text += text
            agentsChanged()
        } else {
            var entry = Entry(kind: kind, text: text)
            entry.done = true
            blocks[key] = entry.id
            laneAppend(agent: agent, entry)
        }
        changed(at: cardIndex(agent))
    }

    func changed(at index: Int? = nil) { view?.changed(at: index) }
    func mark(_ index: Int?) { view?.mark(index) }
    func rebuild() { view?.rebuild() }
    func invalidateAll() { view?.invalidateAll() }
    func countHidden() { view?.countHidden() }
    func announceFold(_ turn: String) { view?.announceFold(turn) }
    func sending(_ on: Bool) { view?.sending(on, at: Date()) }
    func agentsChanged() { view?.agentsChanged() }
}

extension TranscriptLog.Entry {
    package init(kind: Kind, text: String, done: Bool) {
        self.init(kind: kind, text: text)
        self.done = done
    }
}

extension TranscriptLog.AgentInfo {
    package var statusName: String { "\(status)" }
}
