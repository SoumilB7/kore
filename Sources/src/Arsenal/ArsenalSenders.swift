import Foundation
import KoreCore

extension Chat {
    @MainActor package static var boxKey: (Chat) -> String? = { _ in nil }

    @MainActor package static var boxAlias: (Chat) -> String? = { _ in nil }

    package var arsenalSenderKey: String { Self.boxKey(self) ?? hostKey ?? listedId ?? id.uuidString }

    var arsenalRecordKey: String? { Self.boxKey(self) ?? sessionId ?? resumedId }

    package var arsenalRecord: ArsenalRecord {
        loadArsenalRecord()
        return arsenalRecordKept
    }

    private func loadArsenalRecord() {
        guard let key = arsenalRecordKey, key != arsenalRecordRead else { return }
        let old = arsenalRecordRead
        arsenalRecordRead = key
        let mine = arsenalRecordKept
        arsenalRecordKept = mine.merged(over: ArsenalRecords.read(key) ?? ArsenalRecord())
        let back = takeUnsent()
        if !mine.isEmpty || back { ArsenalRecords.write(arsenalRecordKept, key: key) }
        if let old, !mine.queue.isEmpty, var left = ArsenalRecords.read(old), !left.queue.isEmpty {
            left.queue = []
            ArsenalRecords.write(left, key: old)
        }
    }

    func changeArsenalRecord(_ change: (inout ArsenalRecord) -> Bool) {
        loadArsenalRecord()
        guard change(&arsenalRecordKept), let key = arsenalRecordKey else { return }
        ArsenalRecords.write(arsenalRecordKept, key: key)
    }

    package var asSender: MessageSender {
        MessageSender(
            kind: .chat, key: arsenalSenderKey, name: Self.senderName(title), short: arsenalShort,
            device: Self.boxAlias(self))
    }

    package static func senderName(_ title: String) -> String {
        String(title.filter { !"\u{201C}\u{201D}\"\n\r".contains($0) }.prefix(60))
    }

    func bindSender(_ sender: MessageSender, to id: String, text: String, startsTurn: Bool) {
        changeArsenalRecord { record in
            record.add(sender, id: id, text: text)
            return true
        }
        arsenalAwaitingTurn = startsTurn ? id : nil
    }

    package func heardSender(_ sender: MessageSender, id: String, text: String) {
        loadArsenalRecord()
        guard arsenalRecordKept.sender(for: id) == nil else { return }
        changeArsenalRecord { record in
            record.add(sender, id: id, text: text)
            return true
        }
    }

    func wireSenders(_ store: any ChatTranscript) {
        store.log.senderOf = { [weak self] id, text, replayed in
            guard let self else { return nil }
            loadArsenalRecord()
            guard !arsenalRecordKept.messages.isEmpty else { return nil }
            var found: MessageSender?
            changeArsenalRecord { record in
                let bound = record.bind(id: id, text: text, at: replayed ? nil : Date())
                found = bound.sender
                return bound.changed
            }
            return found
        }
    }

    func arsenalRecordSaw(_ event: ChatEvent) {
        switch event {
        case .turnStarted(let turn, let origin, _):
            guard let id = arsenalAwaitingTurn, origin == .user else { return }
            arsenalAwaitingTurn = nil
            changeArsenalRecord { $0.alias(turn, for: id) }
        case .queuedMessage(let id, .nextTurn(let turn)):
            if arsenalAwaitingTurn == id { arsenalAwaitingTurn = nil }
            changeArsenalRecord { $0.alias(turn, for: id) }
        case .sessionIdentified, .conversationReset:
            loadArsenalRecord()
        case .replayed:
            arsenalReadIn(transcriptView)
        case .earlierHistory(false) where !transcriptView.mayHaveLeft:
            arsenalPrune(transcriptView, whole: true)
        default:
            break
        }
    }

    func arsenalReadIn(_ store: any ChatTranscript) {
        let messages = store.entries.filter { $0.kind == .user && $0.source != nil || $0.takenID != nil }
            .map { (id: $0.source ?? $0.takenID ?? "", text: $0.text) }
        var source: ArsenalRecord?
        if let origin = arsenalOrigin {
            arsenalOrigin = nil
            if arsenalRecord.messages.isEmpty { source = ArsenalRecords.read(origin) }
        }
        if arsenalRecord.carried != nil { source = arsenalRecordKept }
        if let source, !source.isEmpty {
            let mapped = source.remapped(onto: messages)
            changeArsenalRecord { record in
                if record.carried != nil { record = ArsenalRecord() }
                record = mapped.merged(over: record)
                return true
            }
            rebindSenders(store)
        }
        arsenalPrune(store, whole: false)
        store.log.placeChips(arsenalRecordKept.chips)
    }

    func arsenalPrune(_ store: any ChatTranscript, whole: Bool) {
        guard !arsenalRecordKept.isEmpty else { return }
        let held = Set(store.entries.flatMap { [$0.source, $0.takenID].compactMap { $0 } } + store.log.turns.keys)
        guard !held.isEmpty else { return }
        changeArsenalRecord { record in
            let before = record
            if whole { record.prune(keeping: held) } else { record.prune(tail: held) }
            return record != before
        }
    }

    private func rebindSenders(_ store: any ChatTranscript) {
        let log = store.log
        for i in log.entries.indices where log.entries[i].kind == .user && log.entries[i].sender == nil {
            if let id = log.entries[i].source ?? log.entries[i].takenID, let sender = arsenalRecordKept.sender(for: id) {
                log.entries[i].sender = sender
                log.changed(at: i)
            }
        }
    }

    var continuesFor: MessageSender? {
        guard let last = transcriptView.log.entries.last(where: { $0.kind == .user && !$0.local }), let sender = last.sender, sender.kind == .chat
        else { return nil }
        return sender
    }

    package func sendContinuing(_ text: String) -> Bool {
        guard let sender = continuesFor else { return sendFromLink(text, done: nil) }
        let keptKey = arsenalRecordKept.reportTo
        let id = UUID().uuidString.lowercased()
        bindSender(sender, to: id, text: text, startsTurn: true)
        guard sendFromLink(text, giveBack: false, id: id) else {
            changeArsenalRecord { record in
                record.messages.removeAll { $0.ids.contains(id) }
                return true
            }
            return false
        }
        if let keptKey, keptKey == sender.key {
            arsenalReportTo = senderChat(keptKey)?.id
            arsenalCardsReported = []
            keepReportTo(keptKey)
        }
        return true
    }

    func keepReportTo(_ key: String?) {
        changeArsenalRecord { record in
            guard record.reportTo != key else { return false }
            record.reportTo = key
            return true
        }
    }

    @MainActor package static var arsenalChat: ((_ key: String) -> Chat?)?

    package var pendingReports: [MessageSender] { arsenalRecord.pending }

    package func arsenalQueueReport(_ report: MessageSender) {
        changeArsenalRecord { record in
            record.pending.append(report)
            return true
        }
        arsenalWakeSoon()
    }

    package var takesReportsNow: Bool { takesReports?() ?? true }

    package static let arsenalReportKeep: TimeInterval = 24 * 3600

    package var arsenalReportsHeld: Bool {
        get { reportsHeld }
        set { if reportsHeld != newValue { reportsHeld = newValue } }
    }

    package func arsenalHoldReport(_ report: MessageSender) {
        changeArsenalRecord { record in
            record.pending.append(report)
            return true
        }
        arsenalReportsHeld = true
    }

    @MainActor package static func arsenalHoldReport(_ report: MessageSender, recordKey key: String) {
        var record = ArsenalRecords.read(key) ?? ArsenalRecord()
        record.pending.removeAll { arsenalNow().timeIntervalSince($0.at) >= arsenalReportKeep }
        record.pending.append(report)
        ArsenalRecords.write(record, key: key)
    }

    package func arsenalReportsBack() {
        guard !arsenalRecord.pending.isEmpty else {
            arsenalReportsHeld = false
            return
        }
        arsenalWakeSoon()
    }

    @discardableResult func arsenalDropStaleReports() -> Bool {
        let now = Self.arsenalNow()
        if arsenalRecord.pending.contains(where: { now.timeIntervalSince($0.at) >= Self.arsenalReportKeep }) {
            changeArsenalRecord { record in
                record.pending.removeAll { now.timeIntervalSince($0.at) >= Self.arsenalReportKeep }
                return true
            }
        }
        if arsenalRecordKept.pending.isEmpty { arsenalReportsHeld = false }
        return !arsenalRecordKept.pending.isEmpty
    }

    package func arsenalTakeReports() -> [MessageSender] {
        guard arsenalDropStaleReports() else { return [] }
        let reports = arsenalRecord.pending
        arsenalReportsHeld = false
        let log = transcriptView.log
        let last = log.entries.last { $0.source != nil || $0.takenID != nil }
        let anchor = last?.source ?? last?.takenID
        changeArsenalRecord { record in
            record.pending = []
            record.delivered(reports, anchor: anchor, turn: log.current ?? log.latestTurn)
            return true
        }
        for report in reports { log.reportChip(report) }
        return reports
    }

    var arsenalIdle: Bool {
        !closed && !status.isRunning && queuedCount == 0 && heldForCompactionCount == 0 && !context.compacting && !awaitingHistory
    }

    static let arsenalWakeWindow = Duration.milliseconds(400)

    @MainActor static var arsenalSchedule: (_ delay: Duration, _ work: @escaping @MainActor () -> Void) -> Void = { delay, work in
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            work()
        }
    }

    func arsenalWakeSoon() {
        guard !arsenalWakeDue, arsenalDropStaleReports() else { return }
        guard takesReportsNow else {
            arsenalReportsHeld = true
            return
        }
        arsenalReportsHeld = false
        guard arsenalIdle else { return }
        arsenalWakeDue = true
        Self.arsenalSchedule(Self.arsenalWakeWindow) { [weak self] in
            guard let self else { return }
            arsenalWakeDue = false
            arsenalWake()
        }
    }

    func arsenalWake() {
        let reports = arsenalRecord.pending
        guard !reports.isEmpty, arsenalIdle, takesReportsNow else { return }
        arsenalReportsHeld = false
        let text = MessageSender.wakeText(reports)
        let id = UUID().uuidString.lowercased()
        let (kept, keptKey, reported) = (arsenalReportTo, arsenalRecordKept.reportTo, arsenalReported)
        changeArsenalRecord { record in
            record.pending = []
            return true
        }
        bindSender(.wake(reports), to: id, text: text, startsTurn: true)
        if sendFromLink(text, giveBack: false, id: id) {
            arsenalWakeTurnDue = true
            arsenalWakeID = id
        } else {
            changeArsenalRecord { record in
                record.pending = reports + record.pending
                record.messages.removeAll { $0.ids.contains(id) }
                return true
            }
        }
        arsenalReportTo = kept
        keepReportTo(keptKey)
        arsenalReported = reported
    }

    func arsenalWakeIfDue(_ event: ChatEvent) {
        guard !arsenalRecord.pending.isEmpty else { return }
        switch event {
        case .turnFinished, .exited, .compacted, .compactionFailed, .compactionStopped, .replayed, .queuedMessage(_, .dropped):
            arsenalWakeSoon()
        default:
            break
        }
    }

    func arsenalRolledBack(_ cut: Set<String>) {
        guard !cut.isEmpty else { return }
        changeArsenalRecord { record in
            let before = record
            record.drop(cut)
            return record != before
        }
    }
}

extension ArsenalRecords {
    @MainActor package static func carry(from: String, to: String, move: Bool = false) {
        guard from != to, let record = read(from), !record.isEmpty else { return }
        var carried = record
        carried.carried = from
        carried.pending = []
        carried.reportTo = nil
        write(carried, key: to)
        if move { remove(from) }
    }
}
