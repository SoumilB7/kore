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
    /// that ends or waits).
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
            return wasRunning ? .cliEnded : nil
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
            guard case .turnFinished(let turn, _, _) = event else { return nil }
            let answer = transcriptView.entries.last { $0.kind == .answer && (turn == nil || $0.turn == turn) }
            return MessageSender.lastLine(of: answer?.text)
        }
    }

    private static func isReplayed(_ event: ChatEvent) -> Bool { ChatEngine.isReplay(event) }

    /// After each event: the sender told, once, as the work it gave ends. After a relaunch the
    /// sender is found again by its key in this chat's record.
    func arsenalReportDone(_ event: ChatEvent, wasRunning: Bool) {
        guard let outcome = arsenalReportHow(event, wasRunning: wasRunning) else { return }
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
