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
    /// Keeps a report for a sender that isn't open, by its sender key (Kore's agent channel sets
    /// it): it goes when that chat is open again, for up to a day (`arsenalHoldReport`).
    @MainActor package static var arsenalReportHold: ((_ key: String, _ report: MessageSender) -> Void)?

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
        case .turnFinished(let turn, let outcome, _):
            guard queuedCount == 0 else { return nil }
            if outcome == .interrupted { return .stopped }
            if !approvals.pending.isEmpty { return .waitingOnCard }
            // A turn that did nothing (the CLI's own prompt answered before the sent message
            // was taken: a resumed Claude's scan of tasks its last process left) isn't the
            // work ending: the message's own turn is still to come.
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

    /// Whether `turn` did anything: an answer, a thought, a plan, a tool or an agent of its own.
    /// Read from the end back over that turn's rows only. Nil (a turn with no id): it did.
    func arsenalTurnDidWork(_ turn: TurnID?) -> Bool {
        guard let turn else { return true }
        for entry in transcriptView.entries.reversed() {
            guard let of = entry.turn else { continue }
            if of != turn { return false }
            if [.answer, .thinking, .plan, .tool, .agent].contains(entry.kind) { return true }
        }
        return false
    }

    /// The card a "waiting on a card" report tells of: the first waiting that no report told of yet.
    var arsenalCardToReport: Approval? { approvals.pending.first { !arsenalCardsReported.contains($0.id) } }

    /// The report's last line: the turn's answer's last line, the card's title, or why the CLI ended.
    func arsenalReportLast(_ event: ChatEvent, _ outcome: MessageSender.Outcome) -> String? {
        switch outcome {
        case .waitingOnCard:
            return MessageSender.cut((arsenalCardToReport ?? approvals.pending.first)?.title, max: MessageSender.lastKept)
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
            // A turn of the chat's own that ends having done nothing (or with a message queued
            // after it, whose sender it is then): its report-to was only for this turn.
            if case .turnFinished = event, arsenalRearmed, !arsenalReportHeld, !arsenalCarriesOn { arsenalReportTo = nil }
            return
        }
        guard arsenalReportTo != nil || arsenalRecord.reportTo != nil else { return }
        // Once per card: a card told of already (asked again, or still waiting as the turn
        // ends) says nothing more.
        if outcome == .waitingOnCard, arsenalCardToReport == nil { return }
        // Kore carries the work on by itself (its "Continue" after a compaction or a stalled
        // turn's restart, or at a limit's reset): that turn's end, not this one, is the work's.
        if outcome == .endedTurn || outcome == .stopped, arsenalCarriesOn { return }
        // Not ended yet (background work, a compaction running past the turn, messages sent
        // during one): the report waits, as Kore's queue does (`workEnded`, one rule for both).
        if outcome == .endedTurn, !workEnded {
            arsenalReportHeld = true
            return
        }
        arsenalReport(outcome, after: event)
    }

    /// Work moved while a report waits on it (background work, a compaction, a card): once the
    /// work has ended (`workEnded`), the report goes after `arsenalBackgroundGrace`, unless a
    /// turn starts in it (its end
    /// reports). Work that was stopped says "stopped".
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

    // MARK: Turns a chat starts by itself

    /// How long after a report a turn the chat starts by itself still reports to the same chat.
    package static let arsenalRearmWindow: TimeInterval = 2 * 3600
    /// The time, for the window: a test's in place of the clock.
    @MainActor package static var arsenalNow: () -> Date = { Date() }

    /// A message came, from anyone: what the chat does next is its sender's, and a turn it
    /// starts by itself later owes the last report's chat nothing more.
    func arsenalNewMessage() {
        arsenalReportTo = nil
        arsenalReported = nil
        arsenalRearmed = false
        arsenalWakeTurnDue = false
    }

    /// A turn the chat starts by itself (its CLI's, for a background task's end, a scheduled
    /// job or a turn it began; or Kore's wake for reports waiting), soon after its report went
    /// and with no message since: the chat that sent that work hears once more, as this turn's
    /// work ends (`arsenalReportDone`, `workEnded`). A report still owed (held) goes as it would.
    /// Another session's message (a Claude peer's) is someone else's: nothing.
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
            // A message typed elsewhere (remote control, the Codex app) came into the turn: its
            // work is that sender's now. Kore's own sends drop it as they go (`arsenalNewMessage`).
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

    /// The report, to the chat that sent the work: once as it ends. A card waiting is told of
    /// (once per card) and the sender kept: the work's end, after the card is answered, is told
    /// too.
    private func arsenalReport(_ outcome: MessageSender.Outcome, after event: ChatEvent) {
        arsenalReportHeld = false
        // By its kept key first: the sender as it is now (its CLI restarted, its box relaunched,
        // its `Chat` made again), else the id it had when it sent. Neither open now (closed since
        // it sent): kept for it by its key for when it's back (`arsenalReportKey`, `reportHold`).
        let key = arsenalRecord.reportTo
        arsenalReportKey = key
        let to = key.flatMap({ senderChat($0)?.id }) ?? arsenalReportTo
        guard to != nil || key != nil else { return }
        var report = asSender
        report.kind = .report
        report.outcome = outcome
        report.last = arsenalReportLast(event, outcome)
        if outcome == .waitingOnCard {
            if let card = arsenalCardToReport { arsenalCardsReported.insert(card.id) }
            if let to { arsenalReportTo = to }
        } else {
            // Remembered for a turn the chat starts by itself soon after (`arsenalRearm`); a
            // report such a turn earned doesn't move the window on.
            if outcome == .endedTurn, !arsenalRearmed, let to { arsenalReported = (to, Self.arsenalNow()) }
            arsenalReportTo = nil
            keepReportTo(nil)
        }
        // After this event has been taken in, not inside it.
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
