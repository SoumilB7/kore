import Foundation
import KoreCore
import LinkProtocol
import src

/// The box's own titles and archive for its CLIs' past sessions that aren't box chats (1.9):
/// `history.json` in the box's state (0600). The CLIs' own lists aren't touched.
struct HostHistoryKept: Codable, Sendable, Equatable {
    var titles: [String: String] = [:]
    var archived: Set<String> = []
}

/// Link 1.9: a folder's history on the box, as a Mac window's History shows a folder's: the
/// chats open and closed there, and the past sessions each CLI on the box keeps for that folder. Opened,
/// renamed and archived from any client.
extension HostDaemon {
    private var historyURL: URL { paths.state.appendingPathComponent("history.json") }

    private var kept: HostHistoryKept {
        get {
            if let historyKept { return historyKept }
            let read = (try? Data(contentsOf: historyURL)).flatMap { try? JSONDecoder().decode(HostHistoryKept.self, from: $0) } ?? HostHistoryKept()
            historyKept = read
            return read
        }
        set {
            historyKept = newValue
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(newValue) { try? HostPaths.privateFile(data, to: historyURL) }
        }
    }

    /// The box chat that is, or holds, `id`: by its own id, or by its CLI's session.
    func boxChat(_ id: String) -> HostChat? {
        chats.first { $0.id == id || $0.record.session == id } ?? closedChats.first { $0.id == id || $0.record.session == id }
    }

    /// A folder's history, newest first, as a Mac window's History lists its folder's: its open
    /// chats (`open`), its closed ones, and its CLIs' past sessions that aren't a box chat's;
    /// archived ones only when `archived` (an open chat never is: archiving closes it). An open
    /// chat is as recent as its session's last write, else its last use. Codex lists through its
    /// app-server, so a list may take a moment; nothing runs until a client asks.
    func history(windowId: String, query: String?, archived: Bool) async -> [HistorySession] {
        guard let folder = folder(windowId: windowId) else { return [] }
        let words = query?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        func shown(_ title: String) -> Bool { words.isEmpty || title.lowercased().contains(words) }
        var out: [HistorySession] = closedChats.filter { $0.record.folder == folder && ($0.record.archived == true) == archived && shown($0.title) }.map {
            HistorySession(
                id: $0.id, provider: $0.record.provider, title: $0.title, updatedAt: Int64($0.closedAt.timeIntervalSince1970 * 1000),
                archived: $0.record.archived == true, open: false)
        }
        let open = archived ? [] : chats.filter { $0.record.folder == folder && shown($0.title) }
        let boxSessions = Set((chats + closedChats).compactMap(\.record.session))
        let kept = self.kept
        let list = pastSessions
        let url = URL(fileURLWithPath: folder)
        var updated: [String: Date] = [:]
        for provider in Registry.all {
            for session in await list(provider, url) ?? [] {
                guard !boxSessions.contains(session.id) else {
                    updated[session.id] = session.updated
                    continue
                }
                let title = kept.titles[session.id] ?? session.title
                let isArchived = session.archived || kept.archived.contains(session.id)
                guard isArchived == archived, shown(title) else { continue }
                out.append(
                    HistorySession(
                        id: session.id, provider: provider.id, title: title, updatedAt: Int64(session.updated.timeIntervalSince1970 * 1000),
                        archived: isArchived, open: false))
            }
        }
        // Still open now (none closed while the CLIs listed).
        for hc in open where chats.contains(where: { $0 === hc }) {
            let at = hc.record.session.flatMap { updated[$0] } ?? hc.lastUsed
            out.append(
                HistorySession(id: hc.id, provider: hc.record.provider, title: hc.title, updatedAt: Int64(at.timeIntervalSince1970 * 1000), archived: false, open: true))
        }
        return out.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// `history.open`, `history.rename`, `history.archive`: a closed box chat, or a past session of
    /// the folder's CLIs. The result of an open names the chat (`chatId`, `windowId`).
    func historyOp(_ kind: ControlKind, _ args: ControlArgs, id: String, reply: @escaping @MainActor (LinkMessage.Result) -> Void) -> LinkMessage.Result? {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        guard let session = args.sessionId else { return fail(.invalid, "Name the chat.") }
        let hc = boxChat(session)
        switch kind {
        case .historyOpen:
            // A ceiling with it (Arsenal's open): only ever lowers one, and only that is taken.
            let ceiling = args.settings?.modeCeiling.map { min(ModeCeilings.at(session) ?? .max, $0) }
            if let hc {
                // One moved to another device runs there: never here as well.
                guard hc.ownedHere else { return fail(.busy, "That chat runs on another device now: open it there.") }
                if let ceiling { hc.carry(ChatSettings(modeCeiling: min(hc.modeCeiling ?? .max, ceiling)), draft: false) }
                // Opened, it's no longer archived.
                hc.setArchived(false)
                let open = chats.contains { $0 === hc } ? hc : reopen(hc.id)
                guard let open else { return fail(.goneSession, "That chat isn't kept any more.") }
                return .init(id: id, ok: true, chatId: open.id, windowId: Self.windowID(open.record.folder))
            }
            guard let folder = args.windowId.flatMap(folder(windowId:)) else { return fail(.goneWindow, "Name the folder it's in.") }
            Task {
                // A past session of the folder's CLI: a box chat resuming it.
                guard let (provider, listed) = await pastSession(session, named: args.provider, folder: folder) else {
                    return reply(fail(.goneSession, "That chat isn't in this folder's history."))
                }
                // Opened while its CLI listed it (another client's History, an agent's open): that
                // chat, never a second one on the same session.
                if let open = chats.first(where: { $0.id == session || $0.record.session == session }) {
                    return reply(.init(id: id, ok: true, chatId: open.id, windowId: Self.windowID(open.record.folder)))
                }
                let title = args.title ?? kept.titles[session] ?? (listed.title.isEmpty ? nil : listed.title)
                guard let made = newChat(folder: folder, provider: provider, modelId: nil, title: title, session: session, settings: ceiling.map { ChatSettings(modeCeiling: $0) }) else {
                    return reply(fail(.goneFolder, "That folder isn't on this box."))
                }
                kept.titles[session] = nil
                readInPast(made)
                reply(.init(id: id, ok: true, chatId: made.id, windowId: Self.windowID(folder)))
            }
            return nil
        case .historyRename:
            let title = (args.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let hc {
                hc.setTitle(title)
                if let chat = hc.chat { chat.rename(title) }
                if chats.contains(where: { $0 === hc }) { broadcast(chats: [hc]) }
            } else {
                kept.titles[session] = title
            }
            return .init(id: id, ok: true)
        case .historyArchive:
            let on = args.on ?? true
            if let hc {
                // An open chat archived closes, as a Mac window's tab does.
                if on, chats.contains(where: { $0 === hc }) { close(hc) }
                hc.setArchived(on)
            } else if on {
                kept.archived.insert(session)
            } else {
                kept.archived.remove(session)
            }
            return .init(id: id, ok: true)
        default:
            return fail(.invalid, LinkPolicy.notTaken)
        }
    }

    /// A chat resuming a session the box never logged: its newest page read in without a CLI
    /// (`HostChat.readIn`), so it opens with its history rather than empty until a send. Once
    /// per chat at a time; a chat with a log, a fork, or one moved away is left as it is. One that
    /// gave nothing waits `pastRetry`. Codex's reader starts a process, so a watch-only client
    /// (`watch`) never starts it; Claude's only reads a file.
    func readInPast(_ hc: HostChat, watch: Bool = false) {
        guard let session = hc.record.session, hc.ownedHere, hc.neverLogged, !watch || hc.record.provider == "claude" else { return }
        if let failed = pastFailed[hc.id], now().timeIntervalSince(failed) < pastRetry { return }
        guard readingPast.insert(hc.id).inserted else { return }
        let read = pastPage
        let provider = hc.provider
        let folder = hc.folderURL
        Task {
            let page = await read(provider, session, folder)
            readingPast.remove(hc.id)
            let kept = Set(chats.map(\.id))
            pastFailed = pastFailed.filter { kept.contains($0.key) }
            guard chats.contains(where: { $0 === hc }) else { return }
            guard let page, hc.readIn(page) else {
                pastFailed[hc.id] = now()
                return
            }
            pastFailed[hc.id] = nil
            HostJournal.note("history read in", ["chat": hc.id, "events": "\(page.events.count)", "earlier": "\(page.more)"])
        }
    }

    /// The CLI that lists a past session for the folder, and the session as listed: the CLI
    /// named, else each in turn (Claude's list is a file read; Codex is asked only after).
    private func pastSession(_ session: String, named: String?, folder: String) async -> (String, SessionSummary)? {
        let url = URL(fileURLWithPath: folder)
        let list = pastSessions
        for provider in Registry.all where named == nil || named == provider.id {
            if let found = await list(provider, url)?.first(where: { $0.id == session }) { return (provider.id, found) }
        }
        return nil
    }
}
