import Foundation
import KoreCore

/// A message Kore holds for a chat until the chat's work has ended (the owner, 2026-12-03): the
/// owner's ⌘↩, another chat's `kore_send` (queue, Arsenal's default), or a message its CLI let go
/// as it ended or relaunched. Kept in the chat's record (`ArsenalRecord.queue`, Kore's
/// Application Support, 0600), so it outlives a CLI relaunch, a compaction, an account switch,
/// a rest, its tab's close and Kore's quit. Its CLI gets it as an ordinary message when Kore
/// lets it go; nothing of it is the CLI's or the chat's to hold.
package struct HeldSend: Codable, Equatable, Sendable {
    package var id: String
    package var text: String
    /// Its files, by path.
    package var files: [String] = []
    /// Another chat's (its tag); nil: the owner's.
    package var sender: MessageSender?
    /// The key of the chat told once this message's work ends (`ArsenalRecord.reportTo`).
    package var reportTo: String?
    /// A line only the chat's agent reads with it (`Chat.sendFromLink`'s note).
    package var note: String?
    /// When it was sent: the queue's order, a message its CLI let go back in its place.
    package var at: Date

    package init(id: String, text: String, files: [String] = [], sender: MessageSender? = nil, reportTo: String? = nil, note: String? = nil, at: Date = Date()) {
        (self.id, self.text, self.files, self.sender, self.reportTo, self.note, self.at) = (id, text, files, sender, reportTo, note, at)
    }
}

/// How a message goes: now, to the CLI at once (into its running turn, as the CLI takes one:
/// Claude's queue, Codex's `turn/steer`), or queued, held by Kore until the chat's work has ended.
package enum SendWhen: String, Sendable, CaseIterable {
    case now, queue

    /// An agent's word for it ("now", "queue"); nil or anything else: `fallback`.
    package static func of(_ word: String?, else fallback: SendWhen) -> SendWhen {
        word.flatMap { SendWhen(rawValue: $0.lowercased()) } ?? fallback
    }
}

extension Chat {
    /// The messages Kore holds for this chat, in the order they go.
    package var heldSends: [HeldSend] { arsenalRecord.queue }
    package var heldCount: Int { heldSends.count }

    /// Its work has really ended: the one rule for both the report to the chat that gave it
    /// (`arsenalReportDone`) and Kore's queue (Verifier, 2026-12-03: two rules could disagree).
    /// No turn, nothing its CLI holds, no card, no background work, no compaction and nothing
    /// sent during one, nothing Kore carries on by itself (a Continue, a limit's reset), no
    /// account switch, rollback or wait for the network, and its history in.
    package var workEnded: Bool { !awaitingHistory && idle }

    /// The same, its history in or not: a chat that's opening is idle (a message to it goes, and
    /// its row waits for the history); a held one waits for it, to go after it.
    private var idle: Bool {
        !closed && !accountRestartPending && !isRollingBack && !status.isRunning && !context.compacting
            && heldForCompactionCount == 0 && queuedCount == 0 && approvals.pending.isEmpty && !arsenalBackgroundBusy
            && !arsenalCarriesOn && !isWaitingForNetwork
    }

    /// The last turn ended on the plan's limit, not reset yet: the work has ended (its sender is
    /// told), but a queued message would only end on the limit too, so it waits for the reset.
    private var limitBlocks: Bool { limitReset.map { $0.at > Date() } ?? false }

    /// A queued message goes now rather than wait: none waits before it, the work has ended and
    /// no limit holds it (a Stop holds what was queued then, not what comes after).
    package var queueGoesNow: Bool { heldSends.isEmpty && idle && !limitBlocks }

    /// Holds `text` until the chat's work has ended, then sends it as the composer would; at
    /// once when nothing waits and the work has ended already. Its row shows "Queued" meanwhile,
    /// with its sender's tag. `reportTo`: the key of the chat told once its work ends.
    @discardableResult
    package func queueSend(
        _ text: String, files: [Attachment] = [], sender: MessageSender? = nil, reportTo: String? = nil, note: String? = nil, id: String? = nil
    ) -> String {
        let item = HeldSend(
            id: id ?? UUID().uuidString.lowercased(), text: text, files: files.compactMap { $0.url?.path }, sender: sender,
            reportTo: reportTo, note: note)
        if let sender { tagHeld(item, sender) }
        if queueGoesNow {
            sendHeld(item)
            return item.id
        }
        changeArsenalRecord { record in
            record.queue.append(item)
            return true
        }
        showQueuedRows()
        services.log("queue-held", ["cli": provider.id, "chat": status.sessionId, "id": item.id, "from": sender == nil ? "owner" : "chat"])
        return item.id
    }

    /// A message a Mac held for this chat, drained into its queue (F18): taken once by its id,
    /// in its place by when it was sent; it goes as the work ends, as any held message does.
    package func takeDrained(_ item: HeldSend) -> Bool {
        var took = false
        changeArsenalRecord { record in
            took = record.takeDrained(item)
            return took
        }
        guard took else { return false }
        if let sender = item.sender { tagHeld(item, sender) }
        showQueuedRows()
        releaseHeldSoon()
        return true
    }

    /// A message its CLI let go unsent (its process ended or started again, a Stop dropped it, a
    /// send that failed): Kore holds it, in its place by when it was sent. Never the composer's.
    func holdAgain(id: String, text: String, files: [Attachment], at: Date) {
        let sender = arsenalRecordKept.sender(for: id)
        let reportTo = sender.flatMap { arsenalRecordKept.reportTo == $0.key ? $0.key : nil }
        let item = HeldSend(id: id, text: text, files: files.compactMap { $0.url?.path }, sender: sender, reportTo: reportTo, at: at)
        changeArsenalRecord { record in
            record.queue.removeAll { $0.id == id }
            record.queue.insert(item, at: record.queue.firstIndex { $0.at > at } ?? record.queue.endIndex)
            return true
        }
        showQueuedRows()
        services.log("queue-held", ["cli": provider.id, "chat": status.sessionId, "id": id, "from": "cli"])
    }

    /// Each held message's "Queued" row, once: after the history comes in, or replaces it.
    func showQueuedRows() {
        guard !awaitingHistory else { return }
        let shown = Set(transcriptView.log.queued.map(\.id))
        for item in heldSends where !shown.contains(item.id) {
            // Its tag, from the record (a queue read back after a restart carries its sender).
            if let sender = item.sender, arsenalRecordKept.sender(for: item.id) == nil {
                tagHeld(item, sender)
            }
            let files = services.attachments(item.files.map { URL(fileURLWithPath: $0) })
            dispatch(.messageQueued(id: item.id, text: item.text, attachments: files.map(SentAttachment.init)))
        }
    }

    /// After each event: once the work has ended, the first held message goes. A turn's end goes
    /// at once; background work's end waits `arsenalBackgroundGrace`, as its CLI often starts a
    /// turn for it (that turn's end lets it go). A Stop holds them until a turn starts again.
    func heldAfter(_ event: ChatEvent) {
        if case .turnStarted = event, !ChatEngine.isReplay(event) { heldPaused = false }
        guard !arsenalRecordKept.queue.isEmpty || event.isHistoryIn else { return }
        switch event {
        case .replayed, .historyReplaced:
            showQueuedRows()
            releaseHeldSoon()
        case _ where ChatEngine.isReplay(event):
            break
        case .turnFinished, .exited, .compacted, .compactionFailed, .compactionStopped, .approvalWithdrawn, .queuedMessage(_, .dropped):
            releaseHeldSoon()
        case .commandEnded, .agentFinished:
            guard !arsenalBackgroundBusy else { return }
            Self.arsenalSchedule(Self.arsenalBackgroundGrace) { [weak self] in self?.releaseHeld() }
        default:
            break
        }
    }

    /// `releaseHeld` once the event being taken in has settled.
    func releaseHeldSoon() {
        guard !heldReleaseDue else { return }
        heldReleaseDue = true
        Task { @MainActor [weak self] in
            self?.heldReleaseDue = false
            self?.releaseHeld()
        }
    }

    /// The first held message goes, if the work has ended; the next waits for its turn's end.
    /// Held by the plan's limit, it looks again at the reset.
    func releaseHeld() {
        guard let item = heldSends.first, !heldPaused, workEnded else { return }
        if limitBlocks, let at = limitReset?.at { return releaseAt(at) }
        changeArsenalRecord { record in
            record.queue.removeAll { $0.id == item.id }
            return true
        }
        // Its "Queued" row goes; the message's own row comes as it's sent.
        dispatch(.queuedMessage(id: item.id, .dropped))
        sendHeld(item)
    }

    private func releaseAt(_ at: Date) {
        guard !heldReleaseDue else { return }
        heldReleaseDue = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(1, at.timeIntervalSinceNow + 1)))
            self?.heldReleaseDue = false
            self?.releaseHeld()
        }
    }

    /// Sends a held message as its sender sent it: its tag, its report-to (none for the owner's:
    /// the chat's work is the owner's then), its note. Not sent (its CLI didn't start), it's held
    /// again, first, until a turn starts or the owner sends it.
    private func sendHeld(_ item: HeldSend) {
        heldPaused = false
        arsenalNewMessage()
        arsenalReportTo = item.reportTo.flatMap { senderChat($0)?.id }
        keepReportTo(item.reportTo)
        arsenalCardsReported = []
        if let sender = item.sender { bindSender(sender, to: item.id, text: item.text, startsTurn: true) }
        deliver(item.text, services.attachments(item.files.map { URL(fileURLWithPath: $0) }), id: item.id, note: item.note, giveBack: false, held: item)
    }

    /// Its row's tag: the sender kept under its id, the next turn's own message left as it was.
    private func tagHeld(_ item: HeldSend, _ sender: MessageSender) {
        changeArsenalRecord { record in
            record.add(sender, id: item.id, text: item.text)
            return true
        }
    }

    /// A held message that couldn't go: first again, and the queue waits.
    func heldFailed(_ item: HeldSend) {
        heldPaused = true
        changeArsenalRecord { record in
            record.queue.removeAll { $0.id == item.id }
            record.queue.insert(item, at: 0)
            return true
        }
        showQueuedRows()
    }

    /// The row's "Send now": out of the queue and to the CLI at once, into a running turn as its
    /// CLI takes one.
    package func sendHeldNow(_ id: String) {
        guard let item = heldSends.first(where: { $0.id == id }), !closed, !accountRestartPending else { return }
        changeArsenalRecord { record in
            record.queue.removeAll { $0.id == id }
            return true
        }
        dispatch(.queuedMessage(id: id, .dropped))
        if item.sender == nil { cancelContinue() }
        sendHeld(item)
    }

    /// Held messages its box took into its own queue (the layout switch): gone from here, their
    /// senders kept with the box's.
    package func heldMoved(_ ids: Set<String>) {
        let gone = heldSends.filter { ids.contains($0.id) }.map(\.id)
        guard !gone.isEmpty else { return }
        changeArsenalRecord { record in
            record.queue.removeAll { ids.contains($0.id) }
            return true
        }
        for id in gone { dispatch(.queuedMessage(id: id, .dropped)) }
    }

    /// The row's "Delete": never sent.
    package func deleteHeld(_ id: String) {
        guard heldSends.contains(where: { $0.id == id }) else { return }
        changeArsenalRecord { record in
            record.queue.removeAll { $0.id == id }
            record.messages.removeAll { $0.ids.contains(id) }
            return true
        }
        dispatch(.queuedMessage(id: id, .dropped))
        releaseHeldSoon()
    }

    /// The row's "Edit" (the owner's own only): out of the queue, into the composer, to change
    /// and send again.
    package func editHeld(_ id: String) {
        guard let item = heldSends.first(where: { $0.id == id }), item.sender == nil else { return }
        deleteHeld(id)
        let files = services.attachments(item.files.map { URL(fileURLWithPath: $0) })
        if command == nil, draft.isEmpty {
            restoreDraft(item.text, commands: controls.commands)
        } else {
            draft = item.text + "\n" + draft
        }
        attachments = files + attachments
    }

    /// The held message a queued row shows, by its id there; nil for a message its CLI holds.
    package func held(_ id: String) -> HeldSend? { heldSends.first { $0.id == id } }

    /// Its CLI ends for good with messages it hadn't taken (its tab closed): Kore keeps them.
    func keepWaitingOnClose(_ waiting: [(id: String, text: String, files: [Attachment], at: Date)]) {
        for message in waiting { holdAgain(id: message.id, text: message.text, files: message.files, at: message.at) }
    }
}

extension ChatEvent {
    /// A history read in or replacing the one shown.
    var isHistoryIn: Bool {
        switch self {
        case .replayed, .historyReplaced: true
        default: false
        }
    }
}
