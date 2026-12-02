import Foundation

/// A chat's work for another chat ends: that chat is told once (the owner, 2026-11-29). Chat A sends
/// chat B a message; when B's turn ends with nothing left queued, or B stops on a card, and A's
/// message was the last B took (none from the owner or another chat since), Kore has a report for
/// A. It's never a message while A works: it waits in A's record for A's agent to take with its
/// next tool's result, or wakes A with one message once A is idle (`arsenalQueueReport`).
extension Chat {
    /// Hands a report to the chat that sent the work (Kore's agent channel sets it): only to a
    /// chat that's open with its Arsenal on.
    @MainActor package static var arsenalReportSend: ((_ to: UUID, _ from: Chat, _ report: MessageSender) -> Void)?

    /// One report's line (`MessageSender.reportLine`).
    package static func arsenalReportLine(title: String, short: String, outcome: MessageSender.Outcome, last: String? = nil) -> String {
        MessageSender.reportLine(title: title, short: short, outcome: outcome, last: last)
    }

    /// How the work ended, after `event`: nil while it goes on (a turn queued after it, nothing
    /// that ends or waits). A turn that ends with work still running in the background
    /// (`arsenalBackgroundBusy`) hasn't ended it: the report waits (`arsenalReportHeld`).
    func arsenalReportHow(_ event: ChatEvent, wasRunning: Bool) -> MessageSender.Outcome? {
        if Self.isReplayed(event) { return nil }
        switch event {
        case .turnFinished(_, let outcome, _):
            guard queuedCount == 0 else { return nil }
            if outcome == .interrupted { return .stopped }
            return approvals.pending.isEmpty ? .endedTurn : .waitingOnCard
        case .approvalRequested:
            return approvals.pending.isEmpty ? nil : .waitingOnCard
        case .exited:
            return wasRunning || arsenalReportHeld ? .cliEnded : nil
        default:
            return nil
        }
    }

    /// The report's last line: the turn's answer's last line, the card's title, or why the CLI ended.
    func arsenalReportLast(_ event: ChatEvent, _ outcome: MessageSender.Outcome) -> String? {
        switch outcome {
        case .waitingOnCard:
            return MessageSender.cut(approvals.pending.first?.title, max: MessageSender.lastKept)
        case .cliEnded:
            guard case .exited(let status) = event, status != 0, status != 15 else { return nil }
            return "\(provider.name) exited (code \(status))"
        case .endedTurn, .stopped:
            // The turn's answer; after background work ended (no turn of its own), the last one.
            let turn: String? = if case .turnFinished(let turn, _, _) = event { turn } else { nil }
            let answer = transcriptView.entries.last { $0.kind == .answer && (turn == nil || $0.turn == turn) }
            return MessageSender.lastLine(of: answer?.text)
        }
    }

    private static func isReplayed(_ event: ChatEvent) -> Bool { ChatEngine.isReplay(event) }

    /// Work this chat's agent left running past its turn: a sub-agent still running, or a
    /// command Stop applies to (a background shell, a Monitor, a Codex background terminal; an
    /// armed scheduled job isn't one). Its end wakes the agent for a turn of its own.
    package var arsenalBackgroundBusy: Bool {
        if !commands.stoppable.isEmpty { return true }
        let log = transcriptView.log
        return log.agentOrder.contains { log.agent($0)?.status == .running }
    }

    /// How long a chat whose background work ended stays quiet before its report goes: its CLI
    /// usually starts a turn for that end at once, and that turn's end says it instead.
    package static let arsenalBackgroundGrace = Duration.seconds(3)

    /// After each event: the sender told, once, as the work it gave ends. A turn that ends with
    /// background work running holds the report (the sender kept across the turns that work
    /// wakes); stopped, a card and an ended CLI say so at once. After a relaunch the sender is
    /// found again by its key in this chat's record.
    func arsenalReportDone(_ event: ChatEvent, wasRunning: Bool) {
        guard let outcome = arsenalReportHow(event, wasRunning: wasRunning) else {
            if arsenalReportHeld { arsenalHeldWorkMoved(event) }
            return
        }
        guard arsenalReportTo != nil || arsenalRecord.reportTo != nil else { return }
        if outcome == .endedTurn, arsenalBackgroundBusy {
            arsenalReportHeld = true
            return
        }
        arsenalReport(outcome, after: event)
    }

    /// Background work moved while a report waits on it: once none runs and the chat is idle,
    /// the report goes after `arsenalBackgroundGrace`, unless a turn starts in it (its end
    /// reports). Work that was stopped says "stopped".
    private func arsenalHeldWorkMoved(_ event: ChatEvent) {
        switch event {
        case .commandEnded(_, let state, _):
            arsenalHeldStopped = Self.stopped(state)
        case .agentFinished(_, let status, _):
            arsenalHeldStopped = status == .stopped
        default:
            return
        }
        guard !arsenalBackgroundBusy, !status.isRunning, queuedCount == 0 else { return }
        Self.arsenalSchedule(Self.arsenalBackgroundGrace) { [weak self] in
            guard let self, self.arsenalReportHeld, !self.closed, !self.status.isRunning, self.queuedCount == 0, !self.arsenalBackgroundBusy else { return }
            self.arsenalReport(self.arsenalHeldStopped ? .stopped : .endedTurn, after: event)
        }
    }

    private static func stopped(_ state: ActiveCommand.State) -> Bool {
        switch state {
        case .stopped, .interrupted, .deleted: true
        default: false
        }
    }

    /// The report, to the chat that sent the work: once.
    private func arsenalReport(_ outcome: MessageSender.Outcome, after event: ChatEvent) {
        arsenalReportHeld = false
        guard let to = arsenalReportTo ?? arsenalRecord.reportTo.flatMap({ Self.arsenalChat?($0)?.id }) else { return }
        arsenalReportTo = nil
        keepReportTo(nil)
        var report = asSender
        report.kind = .report
        report.outcome = outcome
        report.last = arsenalReportLast(event, outcome)
        // After this event has been taken in, not inside it.
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            Self.arsenalReportSend?(to, self, report)
        }
    }
}
