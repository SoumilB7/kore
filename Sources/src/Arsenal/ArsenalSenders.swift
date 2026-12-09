import Foundation
import KoreCore

/// A chat's Arsenal messages and reports, kept in its record (`ArsenalRecord`): a message's
/// sender bound as it's sent, under Kore's id for it, then under its CLI's id once known (a
/// Codex turn's id names its first message in a replay); one read back under an id Kore never
/// saw, by its text. Reports for this chat wait in its record until its agent takes them with a
/// tool's result (`arsenalTakeReports`), or, the chat idle, one wake message carries them all.
extension Chat {
    /// A box chat's id on the Mac (KoreUI's `BoxChatServices`); nil for any other chat.
    @MainActor package static var boxKey: (Chat) -> String? = { _ in nil }

    /// The box a box chat runs on (its alias); nil for a chat on this Mac.
    @MainActor package static var boxAlias: (Chat) -> String? = { _ in nil }

    /// What names this chat as a sender across a relaunch: a box chat's id (on kore-host, its
    /// own, `hostKey`), else its CLI session's (its History id), else this run's id
    /// (`Workspace.openerKey`).
    package var arsenalSenderKey: String { Self.boxKey(self) ?? hostKey ?? listedId ?? id.uuidString }

    /// What its record is kept under: a box chat's id, else its CLI session's (the one it was
    /// reopened from, until its CLI names its own); nil before it has one.
    package var arsenalRecordKey: String? { Self.boxKey(self) ?? sessionId ?? resumedId }

    /// The record, with the one on disk taken in once the chat knows its key.
    package var arsenalRecord: ArsenalRecord {
        loadArsenalRecord()
        return arsenalRecordKept
    }

    /// Read again under a new key (a session the CLI named, a compaction's new one): what this
    /// run kept goes with it, so the same messages keep their senders across it.
    private func loadArsenalRecord() {
        guard let key = arsenalRecordKey, key != arsenalRecordRead else { return }
        let old = arsenalRecordRead
        arsenalRecordRead = key
        let mine = arsenalRecordKept
        arsenalRecordKept = mine.merged(over: ArsenalRecords.read(key) ?? ArsenalRecord())
        if !mine.isEmpty { ArsenalRecords.write(arsenalRecordKept, key: key) }
        // Kore's queue went with it: the old key's record holds it no more, so nothing goes twice.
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

    /// This chat as a message's sender, now.
    package var asSender: MessageSender {
        MessageSender(
            kind: .chat, key: arsenalSenderKey, name: Self.senderName(title), short: shortID,
            device: Self.boxAlias(self))
    }

    /// A title as a sender's name: no quotes or line breaks, at most 60 characters.
    package static func senderName(_ title: String) -> String {
        String(title.filter { !"\u{201C}\u{201D}\"\n\r".contains($0) }.prefix(60))
    }

    /// The message Kore sends as `id` is `sender`'s: its row shows the sender once it's made.
    /// `startsTurn`: it goes now, not queued, so the next turn the CLI starts is its own.
    func bindSender(_ sender: MessageSender, to id: String, text: String, startsTurn: Bool) {
        changeArsenalRecord { record in
            record.add(sender, id: id, text: text)
            return true
        }
        arsenalAwaitingTurn = startsTurn ? id : nil
    }

    /// A message's sender as the box this chat runs on keeps it by the message's id
    /// (`StreamItem.from`): kept here too, unless this Mac bound one already.
    package func heardSender(_ sender: MessageSender, id: String, text: String) {
        loadArsenalRecord()
        guard arsenalRecordKept.sender(for: id) == nil else { return }
        changeArsenalRecord { record in
            record.add(sender, id: id, text: text)
            return true
        }
    }

    /// Senders found by the ids messages go by; until a message's id is known (a box's own id
    /// for it, an id read back Kore never saw), by its text: live, within `textWindow` of now;
    /// read back (`replayed`), at any time. Each message binds once.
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

    /// After each event: a sent message's CLI id kept beside Kore's (the turn it started), the
    /// record taken in once the chat knows its session, and a history read in given its chips.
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
            // The whole history is read in: what it no longer has is gone.
            arsenalPrune(transcriptView, whole: true)
        default:
            break
        }
    }

    /// A history read in (History, a relaunch, a fork's): a carried record (a fork's, a copy's)
    /// takes this session's ids; a whole history drops what it no longer has; delivered
    /// reports go back where they were given.
    func arsenalReadIn(_ store: any ChatTranscript) {
        let messages = store.entries.filter { $0.kind == .user && $0.source != nil || $0.takenID != nil }
            .map { (id: $0.source ?? $0.takenID ?? "", text: $0.text) }
        // A fork's record is its original's; a copy's came with it (`ArsenalRecords.carry`).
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

    /// What the history read in no longer has, gone from the record: `whole` (its CLI says there
    /// are no earlier pages), all of it; else only what its last pages should hold.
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

    /// Each message row given its sender again from the record (after it took new ids).
    private func rebindSenders(_ store: any ChatTranscript) {
        let log = store.log
        for i in log.entries.indices where log.entries[i].kind == .user && log.entries[i].sender == nil {
            if let id = log.entries[i].source ?? log.entries[i].takenID, let sender = arsenalRecordKept.sender(for: id) {
                log.entries[i].sender = sender
                log.changed(at: i)
            }
        }
    }

    /// The report-to chat's key, kept with the record (nil: none).
    func keepReportTo(_ key: String?) {
        changeArsenalRecord { record in
            guard record.reportTo != key else { return false }
            record.reportTo = key
            return true
        }
    }

    /// An open chat by its sender key (`arsenalSenderKey`); set by the agent channel.
    @MainActor package static var arsenalChat: ((_ key: String) -> Chat?)?

    // MARK: Reports for this chat

    /// Reports waiting for this chat's agent.
    package var pendingReports: [MessageSender] { arsenalRecord.pending }

    /// A chat's work for this one ended: its report waits for this chat's agent, which takes it
    /// with its next tool's result, or, the chat idle, with one wake message.
    package func arsenalQueueReport(_ report: MessageSender) {
        changeArsenalRecord { record in
            record.pending.append(report)
            return true
        }
        arsenalWakeSoon()
    }

    /// Whether its agent takes reports now: its Arsenal on (`takesReports`, set by Kore and a box).
    package var takesReportsNow: Bool { takesReports?() ?? true }

    /// How long a report waits for a sender that can't take it (closed, or its Arsenal off).
    package static let arsenalReportKeep: TimeInterval = 24 * 3600

    /// Reports wait here that its agent can't take yet (its Arsenal off): its tab's dot.
    package var arsenalReportsHeld: Bool {
        get { reportsHeld }
        set { if reportsHeld != newValue { reportsHeld = newValue } }
    }

    /// A report for this chat while its agent can't take it: kept with its others, no wake, and
    /// its tab's dot; it goes once its Arsenal is on (`arsenalReportsBack`), for up to a day.
    package func arsenalHoldReport(_ report: MessageSender) {
        changeArsenalRecord { record in
            record.pending.append(report)
            return true
        }
        arsenalReportsHeld = true
    }

    /// A report for a chat that isn't open: kept in its record (by `key`, its record's) for when
    /// it opens again (`arsenalWakeIfDue` on its history), for up to a day.
    @MainActor package static func arsenalHoldReport(_ report: MessageSender, recordKey key: String) {
        var record = ArsenalRecords.read(key) ?? ArsenalRecord()
        record.pending.removeAll { arsenalNow().timeIntervalSince($0.at) >= arsenalReportKeep }
        record.pending.append(report)
        ArsenalRecords.write(record, key: key)
    }

    /// The sender can take its reports again (opened, or its Arsenal on): those kept go now.
    package func arsenalReportsBack() {
        guard !arsenalRecord.pending.isEmpty else {
            arsenalReportsHeld = false
            return
        }
        arsenalWakeSoon()
    }

    /// Drops reports kept a day or more; says whether any are left.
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

    /// The waiting reports, given to this chat's agent with a tool's result: each a chip here
    /// from now on, after the message before it (its CLI id), kept so it shows there again.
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

    /// Idle: no turn, nothing waiting to go, no compaction, its history in.
    package var arsenalIdle: Bool {
        !closed && !status.isRunning && queuedCount == 0 && heldForCompactionCount == 0 && !context.compacting && !awaitingHistory
    }

    /// How long reports that arrive together wait to share one wake.
    package static let arsenalWakeWindow = Duration.milliseconds(400)

    /// Runs `work` after `delay`: a test's virtual clock in place of the real one.
    @MainActor package static var arsenalSchedule: (_ delay: Duration, _ work: @escaping @MainActor () -> Void) -> Void = { delay, work in
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            work()
        }
    }

    /// A wake soon, once, while reports wait: those that come meanwhile go with it.
    func arsenalWakeSoon() {
        guard !arsenalWakeDue, arsenalDropStaleReports() else { return }
        // Its agent can't take them now (its Arsenal off): they wait, its tab says so.
        guard takesReportsNow else {
            arsenalReportsHeld = true
            return
        }
        // Its agent takes them: with its next tool's result while it works, else this wake.
        arsenalReportsHeld = false
        guard arsenalIdle else { return }
        arsenalWakeDue = true
        Self.arsenalSchedule(Self.arsenalWakeWindow) { [weak self] in
            guard let self else { return }
            arsenalWakeDue = false
            arsenalWake()
        }
    }

    /// One message carrying every waiting report, to a chat that's idle: never one that works
    /// (its next tool's result takes them, or its turn's end wakes it). It earns no report, and
    /// leaves the chat's own report-to as it was.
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
            // Its turn is this chat's own: it may owe its last sender one more report.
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

    /// After each event: a chat that has just gone idle with reports waiting is woken for them.
    func arsenalWakeIfDue(_ event: ChatEvent) {
        // Its record read first: a chat opened again finds the reports kept for it (`.replayed`).
        guard !arsenalRecord.pending.isEmpty else { return }
        switch event {
        case .turnFinished, .exited, .compacted, .compactionFailed, .compactionStopped, .replayed, .queuedMessage(_, .dropped):
            arsenalWakeSoon()
        default:
            break
        }
    }

    /// A rollback cut these messages (their keys): their senders and the chips given after them go.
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
    /// A chat copied or moved to a session of its own (`to`): its record goes with it, its ids
    /// the old session's until the copy's history is read in (`ArsenalRecord.remapped`).
    /// `move`: the old one's record goes.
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
