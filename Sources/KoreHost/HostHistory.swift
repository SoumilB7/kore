import Foundation
import KoreCore
import LinkProtocol
import src

struct HostHistoryKept: Codable, Sendable, Equatable {
    var titles: [String: String] = [:]
    var archived: Set<String> = []
}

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

    func boxChat(_ id: String) -> HostChat? {
        chats.first { $0.id == id || $0.record.session == id } ?? closedChats.first { $0.id == id || $0.record.session == id }
    }

    func history(windowId: String, query: String?, archived: Bool) async -> [HistorySession] {
        guard let folder = folder(windowId: windowId) else { return [] }
        let words = (query ?? "").lowercased().split(separator: " ")
        func shown(_ title: String) -> Bool { words.allSatisfy { title.lowercased().contains($0) } }
        var out: [HistorySession] = closedChats.filter { $0.record.folder == folder && ($0.record.archived == true) == archived && shown($0.title) }.map {
            HistorySession(
                id: $0.id, provider: $0.record.provider, title: $0.title, updatedAt: Int64($0.closedAt.timeIntervalSince1970 * 1000),
                archived: $0.record.archived == true, open: false, sessionId: $0.record.session)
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
        for hc in open where chats.contains(where: { $0 === hc }) {
            let at = hc.record.session.flatMap { updated[$0] } ?? hc.lastUsed
            out.append(
                HistorySession(
                    id: hc.id, provider: hc.record.provider, title: hc.title, updatedAt: Int64(at.timeIntervalSince1970 * 1000), archived: false, open: true,
                    sessionId: hc.record.session))
        }
        return out.sorted { $0.updatedAt > $1.updatedAt }
    }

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
                let open = chats.contains { $0 === hc }
                if on, open, args.force != true, hc.running { return fail(.confirmClose, "It's working; archiving stops it. Send again with force to archive.") }
                if on, open { close(hc) }
                hc.setArchived(on)
            } else if on {
                kept.archived.insert(session)
            } else {
                kept.archived.remove(session)
            }
            return .init(id: id, ok: true)
        }
    }

    func pastArchived(_ session: String) -> Bool {
        if let hc = boxChat(session) { return hc.record.archived == true }
        return kept.archived.contains(session)
    }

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
        if let held = sides?.refusal(Self.standard(folder)) { return .failure(OpenRefusal(held.code, .refused, held.message)) }
        guard let made = newChat(folder: folder, provider: provider, modelId: nil, title: kept.titles[session] ?? title, session: session, shape: shape) else {
            return .failure(OpenRefusal(.goneFolder, .noWindow, "That folder isn't on this box."))
        }
        kept.titles[session] = nil
        if let level = made.record.modeCeiling { ModeCeilings.put(level, for: session) }
        readInPast(made)
        return .success((made, .created))
    }

    static func lower(_ record: inout ChatRecord, to ceiling: Int, provider: ProviderDescriptor) {
        let level = min(record.modeCeiling ?? .max, ceiling)
        record.modeCeiling = level
        guard let mode = record.mode, provider.held(mode, under: level) != mode else { return }
        record.mode = provider.held(LinkPolicy.cappedMode(mode, provider: provider.id), under: level)
    }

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

    func pastSession(_ session: String, named: String?, folder: String) async -> (String, SessionSummary)? {
        let url = URL(fileURLWithPath: folder)
        let list = pastSessions
        for provider in Registry.all where named == nil || named == provider.id {
            if let found = await list(provider, url)?.first(where: { $0.id == session }) { return (provider.id, found) }
        }
        return nil
    }
}
