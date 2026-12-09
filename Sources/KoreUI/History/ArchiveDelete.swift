import AppKit
import KoreCore
import src

extension Workspace {
    struct ArchiveDeletion {
        var going: [SessionSummary] = []
        var staying: [(session: SessionSummary, why: String)] = []
        var bytes: Int64 = 0
    }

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

    private static var openChats: [Chat] { all.allObjects.filter { !$0.isClosed }.flatMap(\.arsenalChats) }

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

    private func files(of session: SessionSummary) -> [URL] {
        let provider = Registry.provider(for: session.agent)
        if let seam = StorylineSeams.sessionFiles { return seam(provider.id, session.id) }
        return provider.sessionFiles(session, folder)
    }

    static func deleteQuestion(_ plan: ArchiveDeletion) -> (title: String, detail: String) {
        let title = plan.going.count == 1
            ? "Delete “\(plan.going[0].title)” for good?" : "Delete \(plan.going.count) chats for good?"
        var lines = [
            "Frees \(SessionDelete.shown(plan.bytes)). \(plan.going.count == 1 ? "Its transcript is" : "Their transcripts are") removed from this Mac at once, not to the Trash: this can't be undone."
        ]
        if !plan.staying.isEmpty { lines.append(stayingLine(plan.staying)) }
        return (title, lines.joined(separator: "\n\n"))
    }

    static func stayingLine(_ staying: [(session: SessionSummary, why: String)]) -> String {
        let named = staying.prefix(5).map { "“\($0.session.title)”: \($0.why)" }
        let more = staying.count > 5 ? ["and \(staying.count - 5) more"] : []
        return "Kept: " + (named + more).joined(separator: "; ") + "."
    }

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

    func deleteForGood(_ session: SessionSummary) async -> String? {
        let provider = Registry.provider(for: session.agent)
        let failure: String? =
            if let seam = StorylineSeams.deleteSession { seam(provider.id, session.id) } else { await provider.deleteSession(session, folder) }
        if let failure { return failure }
        forgetRecords(provider: provider.id, session: session.id)
        UILog.event("history-delete", ["cli": provider.id, "chat": session.id])
        return nil
    }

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
