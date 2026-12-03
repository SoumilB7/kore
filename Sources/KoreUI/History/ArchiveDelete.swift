import AppKit
import KoreCore
import src

/// Deleting archived chats for good (the owner via Kore-main, 2026-12-03: "some archive chats are
/// never needed again and it could free up a lot of space"). Only the owner, from History's
/// archive (a row's Delete, or Delete all), after one confirm that names the count and the space:
/// no Arsenal tool, `kore` verb, box or phone reaches it, as it can't be undone. Each CLI deletes
/// its own way (`ProviderDescriptor.deleteSession`); Kore's own records of the chat go too.
///
/// Never from under a chat: one open in a tab, one an open chat was resumed or forked from, and
/// one a fork Kore made reads (its CLI hasn't made the fork's own files yet) stay, and the
/// confirm says why. A box's chats stay on the box for now: delete isn't over the link.
extension Workspace {
    /// What a delete would do: the chats that go, those that stay and why, the space it frees.
    struct ArchiveDeletion {
        var going: [SessionSummary] = []
        var staying: [(session: SessionSummary, why: String)] = []
        var bytes: Int64 = 0
    }

    /// Why an archived chat can't be deleted now; nil when it can.
    func deleteHold(_ session: SessionSummary) -> String? {
        guard session.archived else { return "it isn't archived" }
        if box != nil || boxRowPlace(session.id) != nil { return "it's on a box: delete there isn't in Kore yet" }
        let provider = Registry.provider(for: session.agent).id
        if openTab(for: session.id) != nil { return "it's open in a tab" }
        let open = Self.openChats
        if open.contains(where: { $0.provider.id == provider && ($0.listedId == session.id || $0.resumedId == session.id) }) {
            return "it's open in another window"
        }
        if open.contains(where: { $0.provider.id == provider && $0.fork?.from == session.id }) {
            return "an open fork reads its history"
        }
        if KoreForks.shared.forks(cli: provider, folder: folder).contains(where: { $0.from == session.id && !$0.made }) {
            return "a fork of it not yet started reads its history"
        }
        return nil
    }

    /// Every chat open in a Kore window now, boards' tiles too.
    private static var openChats: [Chat] { all.allObjects.filter { !$0.isClosed }.flatMap(\.arsenalChats) }

    /// The plan for `sessions`: those that go, those that stay, and what the going free.
    func archiveDeletion(_ sessions: [SessionSummary]) -> ArchiveDeletion {
        var plan = ArchiveDeletion()
        for session in sessions {
            if let why = deleteHold(session) {
                plan.staying.append((session, why))
            } else {
                plan.going.append(session)
                plan.bytes += SessionDelete.bytes(files(of: session))
            }
        }
        return plan
    }

    /// An archived chat's own files (a storyline host's, in its place).
    private func files(of session: SessionSummary) -> [URL] {
        let provider = Registry.provider(for: session.agent)
        if let seam = StorylineSeams.sessionFiles { return seam(provider.id, session.id) }
        return provider.sessionFiles(session, folder)
    }

    /// The confirm's words: "Delete 42 chats for good?", "Frees 3.1 GB. …", and what stays.
    static func deleteQuestion(_ plan: ArchiveDeletion) -> (title: String, detail: String) {
        let title = plan.going.count == 1
            ? "Delete “\(plan.going[0].title)” for good?" : "Delete \(plan.going.count) chats for good?"
        var lines = [
            "Frees \(SessionDelete.shown(plan.bytes)). \(plan.going.count == 1 ? "Its transcript is" : "Their transcripts are") removed from this Mac at once, not to the Trash: this can't be undone."
        ]
        if !plan.staying.isEmpty { lines.append(stayingLine(plan.staying)) }
        return (title, lines.joined(separator: "\n\n"))
    }

    /// "Kept: “Login fix”, as it's open in a tab." One line each, the first five.
    static func stayingLine(_ staying: [(session: SessionSummary, why: String)]) -> String {
        let named = staying.prefix(5).map { "“\($0.session.title)”: \($0.why)" }
        let more = staying.count > 5 ? ["and \(staying.count - 5) more"] : []
        return "Kept: " + (named + more).joined(separator: "; ") + "."
    }

    /// The owner's Delete: asks once, then deletes those that can go. What it says after, nil
    /// when all went as asked.
    @discardableResult
    func deleteArchived(_ sessions: [SessionSummary], in window: NSWindow?) async -> String? {
        let plan = archiveDeletion(sessions)
        guard !plan.going.isEmpty else {
            await KoreAsk.tell("Nothing to delete", detail: Self.stayingLine(plan.staying), key: "delete-archived", in: window)
            return Self.stayingLine(plan.staying)
        }
        let question = Self.deleteQuestion(plan)
        guard await KoreAsk.confirm(question.title, detail: question.detail, yes: "Delete", danger: true, cancelFirst: true, key: "delete-archived", in: window)
        else { return nil }
        var failed: [(session: SessionSummary, why: String)] = []
        for session in plan.going {
            // Looked at again: one may have opened while the confirm was up.
            if let why = deleteHold(session) {
                failed.append((session, why))
            } else if let why = await deleteForGood(session) {
                failed.append((session, why))
            }
        }
        guard !failed.isEmpty else { return nil }
        let line = Self.stayingLine(failed)
        await KoreAsk.tell("\(plan.going.count - failed.count) of \(plan.going.count) deleted", detail: line, key: "delete-archived", in: window)
        return line
    }

    /// One archived chat gone: its CLI's delete (or a storyline host's), then Kore's records of
    /// it. Nil when done, else why not.
    func deleteForGood(_ session: SessionSummary) async -> String? {
        let provider = Registry.provider(for: session.agent)
        let failure: String? =
            if let seam = StorylineSeams.deleteSession { seam(provider.id, session.id) } else { await provider.deleteSession(session, folder) }
        if let failure { return failure }
        forgetRecords(provider: provider.id, session: session.id)
        UILog.event("history-delete", ["cli": provider.id, "chat": session.id])
        return nil
    }

    /// Kore's own records of a chat deleted for good: its fork entry, rollback point, kept
    /// Arsenal tier and message senders, mode and auto-compact memory, an import's carried turns,
    /// a closed tab's draft, its History row. The usage log's lines stay (what was spent, not what was said).
    private func forgetRecords(provider: String, session: String) {
        KoreForks.shared.forget(cli: provider, id: session)
        LastWork.shared.forget(cli: provider, chat: session)
        RollbackPoints.forget(session)
        ArsenalMemory.keep(nil, under: ArsenalMemory.key(cli: provider, session: session))
        ArsenalRecords.remove(session)
        ModeMemory.shared.remember(planAllow: false, chat: session)
        AutoCompactMemory.shared.forget(chat: session)
        HandoffRecords.forget(target: session)
        forgetDeleted(provider: provider, session: session)
    }
}
