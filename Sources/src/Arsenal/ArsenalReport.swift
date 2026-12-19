import Foundation

extension Chat {
    @MainActor package static var arsenalReportSend: ((_ to: UUID, _ from: Chat, _ report: MessageSender) -> Void)?
    @MainActor package static var arsenalReportHold: ((_ key: String, _ report: MessageSender) -> Void)?

    static func arsenalReportLine(title: String, short: String, outcome: MessageSender.Outcome, last: String? = nil) -> String {
        MessageSender.reportLine(title: title, short: short, outcome: outcome, last: last)
    }

    func arsenalReportHow(_ event: ChatEvent, wasRunning: Bool) -> MessageSender.Outcome? {
        if Self.isReplayed(event) { return nil }
        switch event {
        case .turnFinished(let turn, let outcome, _):
            guard queuedCount == 0 else { return nil }
            if outcome == .interrupted { return .stopped }
            if !approvals.pending.isEmpty { return .waitingOnCard }
            // A resumed Claude may run an empty turn (rescanning its last process's tasks) before taking the sent message.
            if outcome == .completed, !arsenalTurnDidWork(turn) { return nil }
            return .endedTurn
        case .approvalRequested:
            return approvals.pending.isEmpty ? nil : .waitingOnCard
        case .exited:
            return wasRunning || arsenalReportHeld ? .cliEnded : nil
        default:
            return nil
        }
    }

    func arsenalTurnDidWork(_ turn: TurnID?) -> Bool {
        guard let turn else { return true }
        for entry in transcriptView.entries.reversed() {
            guard let of = entry.turn else { continue }
            if of != turn { return false }
            if [.answer, .thinking, .plan, .tool, .agent].contains(entry.kind) { return true }
        }
        return false
    }

    var arsenalCardToReport: Approval? { approvals.pending.first { !arsenalCardsReported.contains($0.id) } }

    func arsenalReportLast(_ event: ChatEvent, _ outcome: MessageSender.Outcome) -> String? {
        switch outcome {
        case .waitingOnCard:
            return MessageSender.cut((arsenalCardToReport ?? approvals.pending.first)?.title, max: MessageSender.lastKept)
        case .cliEnded:
            guard case .exited(let status) = event, status != 0, status != 15 else { return nil }
            return "\(provider.name) exited (code \(status))"
        case .endedTurn, .stopped:
            if case .turnFinished(_, let ended, _) = event, let failure = Self.failureLine(ended) { return MessageSender.cut(failure, max: MessageSender.lastKept) }
            let turn: String? = if case .turnFinished(let turn, _, _) = event { turn } else { nil }
            let answer = transcriptView.entries.last { $0.kind == .answer && (turn == nil || $0.turn == turn) }
            return MessageSender.lastLine(of: answer?.text)
        }
    }

    private static func isReplayed(_ event: ChatEvent) -> Bool { ChatEngine.isReplay(event) }

    package var arsenalBackgroundBusy: Bool {
        if !commands.stoppable.isEmpty { return true }
        let log = transcriptView.log
        return log.agentOrder.contains { log.agent($0)?.status == .running }
    }

    static let arsenalBackgroundGrace = Duration.seconds(3)

    func arsenalReportDone(_ event: ChatEvent, wasRunning: Bool) {
        guard let outcome = arsenalReportHow(event, wasRunning: wasRunning) else {
            if arsenalReportHeld { arsenalHeldWorkMoved(event) }
            if case .turnFinished = event, arsenalRearmed, !arsenalReportHeld, !arsenalCarriesOn { arsenalReportTo = nil }
            return
        }
        guard arsenalReportTo != nil || arsenalRecord.reportTo != nil else { return }
        if outcome == .waitingOnCard, arsenalCardToReport == nil { return }
        if outcome == .endedTurn || outcome == .stopped, arsenalCarriesOn { return }
        if outcome == .endedTurn, !workEnded {
            arsenalReportHeld = true
            return
        }
        arsenalReport(outcome, after: event)
    }

    private func arsenalHeldWorkMoved(_ event: ChatEvent) {
        switch event {
        case .commandEnded(_, let state, _):
            arsenalHeldStopped = Self.stopped(state)
        case .agentFinished(_, let status, _):
            arsenalHeldStopped = status == .stopped
        case .compacted, .compactionFailed, .compactionStopped, .approvalWithdrawn:
            break
        default:
            return
        }
        guard workEnded else { return }
        Self.arsenalSchedule(Self.arsenalBackgroundGrace) { [weak self] in
            guard let self, self.arsenalReportHeld, self.workEnded else { return }
            self.arsenalReport(self.arsenalHeldStopped ? .stopped : .endedTurn, after: event)
        }
    }

    static let arsenalRearmWindow: TimeInterval = 2 * 3600
    static let ownerJoinedLine = "The owner joined."

    static func failureLine(_ outcome: TurnOutcome) -> String? {
        switch outcome {
        case .failed(let why), .authFailed(let why), .limited(let why, _): "Failed: " + why
        default: nil
        }
    }
    @MainActor static var arsenalNow: () -> Date = { Date() }

    func arsenalOwnerTyped() {
        guard arsenalReportTo != nil || arsenalRecord.reportTo != nil else { return arsenalNewMessage() }
        arsenalOwnerJoined = true
        arsenalReported = nil
        arsenalRearmed = false
        arsenalWakeTurnDue = false
    }

    func arsenalNewMessage() {
        arsenalReportTo = nil
        arsenalReported = nil
        arsenalRearmed = false
        arsenalWakeTurnDue = false
    }

    func arsenalRearm(_ event: ChatEvent) {
        switch event {
        case .turnStarted(_, let origin, _):
            let woken = arsenalWakeTurnDue
            arsenalWakeTurnDue = false
            if origin == .peer {
                arsenalReported = nil
                return
            }
            guard woken || [.cli, .schedule, .agentFinished].contains(origin), arsenalReportTo == nil, !arsenalReportHeld,
                let reported = arsenalReported, Self.arsenalNow().timeIntervalSince(reported.at) < Self.arsenalRearmWindow
            else { return }
            arsenalReportTo = reported.to
            arsenalRearmed = true
        case .turnOrigin(_, .peer):
            arsenalReported = nil
            if arsenalRearmed { arsenalReportTo = nil }
        case .userMessage(_, _, let id?), .messageQueued(let id, _, _):
            guard arsenalRearmed, status.isRunning, id != arsenalWakeID else { return }
            arsenalReported = nil
            arsenalReportTo = nil
        default:
            break
        }
    }

    private static func stopped(_ state: ActiveCommand.State) -> Bool {
        switch state {
        case .stopped, .interrupted, .deleted: true
        default: false
        }
    }

    private func arsenalReport(_ outcome: MessageSender.Outcome, after event: ChatEvent) {
        arsenalReportHeld = false
        let key = arsenalRecord.reportTo
        arsenalReportKey = key
        let to = key.flatMap({ senderChat($0)?.id }) ?? arsenalReportTo
        guard to != nil || key != nil else { return }
        var report = asSender
        report.kind = .report
        report.outcome = outcome
        report.last = arsenalReportLast(event, outcome)
        if arsenalOwnerJoined, outcome != .waitingOnCard {
            arsenalOwnerJoined = false
            report.last = MessageSender.cut(Self.ownerJoinedLine + (report.last.map { " " + $0 } ?? ""), max: MessageSender.lastKept)
        }
        if outcome == .waitingOnCard {
            if let card = arsenalCardToReport { arsenalCardsReported.insert(card.id) }
            if let to { arsenalReportTo = to }
        } else {
            if outcome == .endedTurn, !arsenalRearmed, let to { arsenalReported = (to, Self.arsenalNow()) }
            arsenalReportTo = nil
            keepReportTo(nil)
        }
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            guard let to else {
                if let key, let hold = self.reportHold { hold(key, report) } else if let key { Self.arsenalReportHold?(key, report) }
                return
            }
            if let handoff = self.reportHandoff { handoff(to, self, report) } else { Self.arsenalReportSend?(to, self, report) }
        }
    }
}
