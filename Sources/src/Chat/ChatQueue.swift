import Foundation
import KoreCore

package struct HeldSend: Codable, Equatable, Sendable {
    package var id: String
    package var text: String
    package var files: [String] = []
    package var sender: MessageSender?
    package var reportTo: String?
    package var note: String?
    package var at: Date

    package init(id: String, text: String, files: [String] = [], sender: MessageSender? = nil, reportTo: String? = nil, note: String? = nil, at: Date = Date()) {
        (self.id, self.text, self.files, self.sender, self.reportTo, self.note, self.at) = (id, text, files, sender, reportTo, note, at)
    }
}

package enum SendWhen: String, Sendable, CaseIterable {
    case now, queue

    package static func of(_ word: String?, else fallback: SendWhen) -> SendWhen {
        word.flatMap { SendWhen(rawValue: $0.lowercased()) } ?? fallback
    }
}

extension Chat {
    package var heldSends: [HeldSend] { arsenalRecord.queue }
    package var heldCount: Int { heldSends.count }

    package var workEnded: Bool { !awaitingHistory && idle }

    private var idle: Bool {
        !closed && !accountRestartPending && !isRollingBack && !status.isRunning && !context.compacting
            && heldForCompactionCount == 0 && queuedCount == 0 && approvals.pending.isEmpty && !arsenalBackgroundBusy
            && !arsenalCarriesOn && !isWaitingForNetwork
    }

    private var limitBlocks: Bool { limitReset.map { $0.at > Date() } ?? false }

    package var queueGoesNow: Bool { heldSends.isEmpty && idle && !limitBlocks }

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

    func showQueuedRows() {
        guard !awaitingHistory else { return }
        let shown = Set(transcriptView.log.queued.map(\.id))
        for item in heldSends where !shown.contains(item.id) {
            if let sender = item.sender, arsenalRecordKept.sender(for: item.id) == nil {
                tagHeld(item, sender)
            }
            let files = services.attachments(item.files.map { URL(fileURLWithPath: $0) })
            dispatch(.messageQueued(id: item.id, text: item.text, attachments: files.map(SentAttachment.init)))
        }
    }

    func heldAfter(_ event: ChatEvent) {
        if !ChatEngine.isReplay(event) {
            if case .userMessage = event { heldPausedPastStart = false }
            if case .turnStarted = event, heldPausedPastStart {
                heldPausedPastStart = false
            } else if event.unpausesHeld || endedUnseen(event) {
                heldPaused = false
            }
        }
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

    func releaseHeldSoon() {
        guard !heldReleaseDue else { return }
        heldReleaseDue = true
        Task { @MainActor [weak self] in
            self?.heldReleaseDue = false
            self?.releaseHeld()
        }
    }

    func releaseHeld() {
        guard let item = heldSends.first, !heldPaused, workEnded else { return }
        if limitBlocks, let at = limitReset?.at { return releaseAt(at) }
        changeArsenalRecord { record in
            record.queue.removeAll { $0.id == item.id }
            return true
        }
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

    private func sendHeld(_ item: HeldSend) {
        heldPaused = false
        if item.sender == nil {
            arsenalOwnerTyped()
        } else {
            arsenalNewMessage()
            arsenalReportTo = item.reportTo.flatMap { senderChat($0)?.id }
            keepReportTo(item.reportTo)
        }
        arsenalCardsReported = []
        if let sender = item.sender { bindSender(sender, to: item.id, text: item.text, startsTurn: true) }
        deliver(item.text, services.attachments(item.files.map { URL(fileURLWithPath: $0) }), id: item.id, note: item.note, giveBack: false, held: item)
    }

    private func tagHeld(_ item: HeldSend, _ sender: MessageSender) {
        changeArsenalRecord { record in
            record.add(sender, id: item.id, text: item.text)
            return true
        }
    }

    func heldFailed(_ item: HeldSend) {
        heldPaused = !interruptedForResources
        changeArsenalRecord { record in
            record.queue.removeAll { $0.id == item.id }
            record.queue.insert(item, at: 0)
            return true
        }
        showQueuedRows()
        if !heldPaused { releaseHeldSoon() }
    }

    private func endedUnseen(_ event: ChatEvent) -> Bool {
        guard case .turnFinished(_, let outcome, _) = event, outcome != .interrupted else { return false }
        return transcriptView.log.endedUnseen
    }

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

    package func heldMoved(_ ids: Set<String>) {
        let gone = heldSends.filter { ids.contains($0.id) }.map(\.id)
        guard !gone.isEmpty else { return }
        changeArsenalRecord { record in
            record.queue.removeAll { ids.contains($0.id) }
            return true
        }
        for id in gone { dispatch(.queuedMessage(id: id, .dropped)) }
    }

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

    package func held(_ id: String) -> HeldSend? { heldSends.first { $0.id == id } }

    static var sendingNow: Set<String> = []
    static let sendLifetime: TimeInterval = 24 * 3600
    static let keptLine = "The chat closed before its CLI took the message: Kore keeps it and sends it when the chat opens again."

    func noteSending(_ item: HeldSend) {
        Self.sendingNow.insert(item.id)
        changeArsenalRecord { record in
            record.sending.removeAll { $0.id == item.id }
            record.sending.append(item)
            return true
        }
    }

    func sendSettled(_ id: String, keep: Bool) {
        Self.sendingNow.remove(id)
        guard !keep else { return }
        changeArsenalRecord { record in
            let had = record.sending.contains { $0.id == id }
            record.sending.removeAll { $0.id == id }
            return had
        }
    }

    func sendDropped(
        _ id: String, _ text: String, _ sent: [Attachment], queued: String?, held: HeldSend?, giveBack: Bool, done: CallOnce?, current: Bool
    ) {
        guard queued == nil else { return }
        sendSettled(id, keep: closed)
        if closed {
            done?(.failure(CallRefusal(Self.keptLine)))
            return
        }
        if current {
            transcriptView.sending(false)
            status.setRunning(false)
        }
        if let held { heldFailed(held) } else if giveBack { giveBackToComposer(text, sent, id: id) }
        done?(.failure(CallRefusal("Not sent: it was stopped first.")))
    }

    func takeUnsent() -> Bool {
        let left = arsenalRecordKept.sending.filter { !Self.sendingNow.contains($0.id) }
        guard !left.isEmpty else { return false }
        let ids = Set(left.map(\.id))
        arsenalRecordKept.sending.removeAll { ids.contains($0.id) }
        for item in left.reversed() where !arsenalRecordKept.queue.contains(where: { $0.id == item.id }) {
            if item.sender == nil, Date().timeIntervalSince(item.at) >= Self.sendLifetime {
                draft = draft.isEmpty ? item.text : item.text + "\n" + draft
                attachments = services.attachments(item.files.map { URL(fileURLWithPath: $0) }) + attachments
            } else {
                arsenalRecordKept.queue.insert(item, at: 0)
            }
        }
        return true
    }

    func keepWaitingOnClose(_ waiting: [(id: String, text: String, files: [Attachment], at: Date)]) {
        for message in waiting { holdAgain(id: message.id, text: message.text, files: message.files, at: message.at) }
    }
}

extension ChatEvent {
    var isHistoryIn: Bool {
        switch self {
        case .replayed, .historyReplaced: true
        default: false
        }
    }

    var unpausesHeld: Bool {
        if case .turnStarted = self { return true }
        if case .notice(let text, true) = self { return GuardLines.isStop(text) }
        return false
    }
}

final class CallOnce: @unchecked Sendable {
    private var done: (@MainActor (Result<Bool, Error>) -> Void)?

    init(_ done: @escaping @MainActor (Result<Bool, Error>) -> Void) { self.done = done }

    @MainActor func callAsFunction(_ result: Result<Bool, Error>) {
        let done = self.done
        self.done = nil
        done?(result)
    }

    deinit {
        guard let done else { return }
        Task { @MainActor in done(.failure(CallRefusal("The message didn't go: the chat started again."))) }
    }
}
