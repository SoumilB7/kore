import AgentTools
import Foundation
import KoreCore
import src

/// Archive through Arsenal (the owner via Kore-main, 2026-12-01), as History's Archive does it: an
/// open chat's tab closes first (as kore_close closes it), then it's archived; a past chat is
/// archived in History; an unarchived one goes back to History, not opened. A box window's go over
/// the link (`history.archive`). Who may is the agent channel's (`AgentChannel.archiveChat`).
extension Workspace {
    /// The History row an open chat is: its CLI session here, its chat id on a box.
    package func arsenalSession(of chat: Chat) -> SessionSummary? {
        let id = box != nil ? (chat.services as? BoxChatServices)?.chatId : chat.listedId
        guard let id, let agent = SessionSummary.Agent(rawValue: chat.providerID) else { return nil }
        return SessionSummary(id: id, agent: agent, title: chat.title, updated: .now)
    }

    /// The open chat a History id names (a tab's CLI session here, its chat id on a box).
    package func arsenalOpenChat(session id: String) -> Chat? { openTab(for: id)?.chat }

    /// A past chat this window's History has, by its id: whole, its short id, or 6 or more letters
    /// of its start (`ShortID.names`).
    package func arsenalPast(_ ref: String) async -> Result<SessionSummary, ArsenalRefusal> {
        let wanted = ref.trimmingCharacters(in: .whitespaces).lowercased()
        func lookup() -> [SessionSummary] {
            let ids = Set(ShortID.matches(wanted, in: historyChats.map(\.id)))
            return historyChats.filter { ids.contains($0.id) }
        }
        var found = lookup()
        // A box's History is read over the link: read again once before saying it has no such chat.
        if found.isEmpty, box != nil {
            await refresh()
            found = lookup()
        }
        guard let summary = found.first(where: { $0.id.lowercased() == wanted }) ?? (found.count == 1 ? found.first : nil) else {
            let named = found.map { "\(shortID($0.id)) \u{201C}\($0.title)\u{201D}" }.joined(separator: ", ")
            return .failure(.init(found.isEmpty ? "No chat in \(folder.lastPathComponent) has the id \u{201C}\(ref)\u{201D}." : "Several past chats match that id: \(named). Name one by its id."))
        }
        if paired != nil, boxRowPlace(summary.id) != nil { return .failure(.init("That chat is on the box: archive it from its History.")) }
        return .success(summary)
    }

    /// An open chat archived: refused as kore_close refuses (it works, or something in it would be
    /// lost; its window's last tab, unless the caller may close the window, which then closes with
    /// it: `closesWindow`); one with no conversation has nothing History keeps.
    package func arsenalArchive(_ chat: Chat, closesWindow: Bool = false) async -> Result<String, ArsenalRefusal> {
        var hold = chat.arsenalCloseHold
        if let box { hold.boxAway = !box.connection.isOnline }
        let boardTab = tabs.first { $0.board?.tile(of: chat) != nil }
        let own = tab(of: chat)
        guard own != nil || boardTab != nil else { return .failure(.init("That chat has no tab in its window.")) }
        let last = own.map(isLast) ?? false
        hold.lastTab = last && !closesWindow
        if let refusal = hold.refusal { return .failure(.init(refusal)) }
        guard let session = arsenalSession(of: chat) else {
            return .failure(.init(Chat.archiveNothingLine))
        }
        let archived = Chat.archivedLine(chat.title, short: shortID(session.id))
        if last {
            // Archived, then the window goes, as its last tab's ⌘W takes it.
            if let why = arsenalWindowHold() { return .failure(.init(why)) }
            await archive(session)
            switch arsenalCloseWindow() {
            case .failure(let refusal): return .failure(.init(archived + " Its window stays: " + refusal.message))
            case .success(let said): return .success(archived + " " + said)
            }
        }
        if let boardTab, let tile = boardTab.board?.tile(of: chat) { detach(tile, from: boardTab, select: false) }
        if let tab = tab(of: chat) { close(tab, remember: false) }
        await archive(session)
        return .success(archived)
    }

    /// A past chat archived in History.
    package func arsenalArchive(past session: SessionSummary) async -> Result<String, ArsenalRefusal> {
        guard !session.archived else { return .failure(.init("It's archived already.")) }
        if openTab(for: session.id) != nil { return .failure(.init("It's open: name it by its tab's id (kore_list_chats).")) }
        await archive(session)
        return .success(Chat.archivedLine(session.title, short: shortID(session.id)))
    }

    /// An archived chat back in History, not opened.
    package func arsenalUnarchive(_ session: SessionSummary) async -> Result<String, ArsenalRefusal> {
        guard session.archived else { return .failure(.init("It isn't archived.")) }
        await unarchive(session, open: false)
        return .success("“\(session.title)” is back in History. kore open \(shortID(session.id)) opens it.")
    }

    /// A History id's short id, its own among this window's History (`ShortID`).
    package func shortID(_ id: String) -> String { ShortID.of(id, among: historyChats.map(\.id)) }

    /// The same with no History to hand (`ShortID.of`).
    package static func shortID(_ id: String) -> String { ShortID.of(id) }
}
