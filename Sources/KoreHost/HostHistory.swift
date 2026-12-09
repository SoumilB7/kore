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
    /// the folder's CLIs. The result of an open names the chat (`chatId`, `windowId`). A grant's
    /// without full control starts no freer than Auto (T3); a phone's opens it in the mode it was
    /// left in, Full access too (D13: the phone may raise a chat's CLI that far with its fingerprint).
    func historyOp(
        _ kind: ControlKind, _ args: ControlArgs, id: String, phone: Bool = false, full: Bool = true,
        reply: @escaping @MainActor (LinkMessage.Result) -> Void
    ) -> LinkMessage.Result? {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        guard let session = args.sessionId else { return fail(.invalid, "Name the chat.") }
        let hc = boxChat(session)
        guard case .history(let op) = kind.route else { return fail(.invalid, LinkPolicy.notTaken) }
        switch op {
        case .historyOpen:
            // A ceiling with it only ever lowers one.
            let cap = !phone && !full ? LinkPolicy.raiseCap.rawValue : nil
            let ceiling = [args.settings?.modeCeiling, cap].compactMap { $0 }.min()
            func answer(_ outcome: Result<(HostChat, OpenOutcome), OpenRefusal>) -> LinkMessage.Result {
                switch outcome {
                case .failure(let refused): fail(refused.code, refused.message)
                case .success(let (open, _)): .init(id: id, ok: true, chatId: open.id, windowId: Self.windowID(open.record.folder))
                }
            }
            let folder = args.windowId.flatMap(folder(windowId:))
            if hc != nil {
                return answer(commitOpen(session, provider: nil, folder: folder, title: nil, ceiling: ceiling, unarchives: true) { _ in .success(nil) })
            }
            guard let folder else { return fail(.goneWindow, "Name the folder it's in.") }
            Task {
                // A past session of the folder's CLI: a box chat resuming it, made once the list
                // says it's there, by what the box holds then (`commitOpen`).
                guard let (provider, listed) = await pastSession(session, named: args.provider, folder: folder) else {
                    return reply(fail(.goneSession, "That chat isn't in this folder's history."))
                }
                let title = args.title ?? kept.titles[session] ?? (listed.title.isEmpty ? nil : listed.title)
                reply(answer(commitOpen(session, provider: provider, folder: folder, title: title, ceiling: ceiling, unarchives: true) { _ in .success(nil) }))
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
        }
    }

    /// Whether a past chat is archived now: a box chat's record, or the box's own list for a CLI's
    /// session.
    func pastArchived(_ session: String) -> Bool {
        if let hc = boxChat(session) { return hc.record.archived == true }
        return kept.archived.contains(session)
    }

    /// One open of a past chat for every caller (a viewer's History, a phone's, a box chat's
    /// agent), done at one moment on the main actor after any wait (CX2-1, CX2-3): the chat open
    /// on its session already (`alreadyOpen`, nothing applied to it), its kept box chat back
    /// (`reopened`), or its CLI's session resumed in a new one (`created`); never a second chat on
    /// one session, nor one that runs on another device now. `terms` judges the caller then, by the
    /// chat as it is then, and gives what it starts with (nil: as kept), written with its record in
    /// the one write that opens it, before it shows or starts (RB1-16). `ceiling` only lowers.
    /// `unarchives`: a viewer's open puts an archived chat back; an agent's is refused.
    func commitOpen(
        _ session: String, provider: String?, folder: String?, title: String?, ceiling: Int?, unarchives: Bool,
        terms: (ChatRecord?) -> Result<OpenTerms?, OpenRefusal>
    ) -> Result<(HostChat, OpenOutcome), OpenRefusal> {
        let moved = OpenRefusal(.busy, .refused, "That chat runs on another device now: open it there.")
        if let open = chats.first(where: { $0.id == session || $0.record.session == session }) {
            guard open.ownedHere else { return .failure(moved) }
            return .success((open, .alreadyOpen))
        }
        if let hc = closedChats.first(where: { $0.id == session || $0.record.session == session }) {
            guard hc.ownedHere else { return .failure(moved) }
            if hc.record.archived == true, !unarchives { return .failure(OpenRefusal(.busy, .refused, Self.archivedLine(hc))) }
            let given: OpenTerms?
            switch terms(hc.record) {
            case .failure(let refused): return .failure(refused)
            case .success(let made): given = made
            }
            let cli = hc.provider
            hc.reshape { record in
                given?.apply(to: &record)
                if let ceiling { Self.lower(&record, to: ceiling, provider: cli) }
                // Opened, it's no longer archived.
                record.archived = nil
            }
            guard let open = reopen(hc.id) else { return .failure(OpenRefusal(.goneSession, .noChat, "That chat isn't kept any more.")) }
            if let kept = open.record.session, let level = open.record.modeCeiling { ModeCeilings.put(level, for: kept) }
            return .success((open, .reopened))
        }
        guard let folder, let provider, let cli = Registry.provider(provider) else { return .failure(OpenRefusal(.goneWindow, .noChat, "Name the folder it's in.")) }
        if kept.archived.contains(session), !unarchives {
            return .failure(OpenRefusal(.busy, .refused, "It's archived: kore unarchive \(AgentRefs.short(session)) puts it back first."))
        }
        let given: OpenTerms?
        switch terms(nil) {
        case .failure(let refused): return .failure(refused)
        case .success(let made): given = made
        }
        let shape: (inout ChatRecord) -> Void = { record in
            given?.apply(to: &record)
            if let ceiling { Self.lower(&record, to: ceiling, provider: cli) }
        }
        guard let made = newChat(folder: folder, provider: provider, modelId: nil, title: kept.titles[session] ?? title, session: session, shape: shape) else {
            return .failure(OpenRefusal(.goneFolder, .noWindow, "That folder isn't on this box."))
        }
        kept.titles[session] = nil
        if let level = made.record.modeCeiling { ModeCeilings.put(level, for: session) }
        readInPast(made)
        return .success((made, .created))
    }

    /// A ceiling an open came with: it only ever lowers the chat's, and puts its mode under it (no
    /// higher than Auto where Auto fits).
    static func lower(_ record: inout ChatRecord, to ceiling: Int, provider: ProviderDescriptor) {
        let level = min(record.modeCeiling ?? .max, ceiling)
        record.modeCeiling = level
        guard let mode = record.mode, provider.held(mode, under: level) != mode else { return }
        record.mode = provider.held(LinkPolicy.cappedMode(mode, provider: provider.id), under: level)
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
    func pastSession(_ session: String, named: String?, folder: String) async -> (String, SessionSummary)? {
        let url = URL(fileURLWithPath: folder)
        let list = pastSessions
        for provider in Registry.all where named == nil || named == provider.id {
            if let found = await list(provider, url)?.first(where: { $0.id == session }) { return (provider.id, found) }
        }
        return nil
    }
}
