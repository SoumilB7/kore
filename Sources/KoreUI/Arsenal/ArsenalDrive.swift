import AgentTools
import Foundation
import HostClient
import KoreCore
import LinkProtocol
import src

extension Chat {
    package func arsenalForkStart(at ref: String?) async -> Result<(start: ForkStart, draft: String), ArsenalRefusal> {
        if let ref, let back = Self.fromEnd(ref) {
            switch await scrollerMessage(back) {
            case .success(let entry):
                guard let start = await forkStart(entry) else { return .failure(.init("Couldn't fork it: the chat says why.")) }
                return .success((start, entry.text))
            case .failure(let refusal): return .failure(refusal)
            }
        }
        let entries = transcript.entries
        guard let ref, !ref.isEmpty else {
            guard let last = entries.last(where: { $0.kind == .answer }) else { return .failure(.init("Nothing to fork yet: it hasn't answered.")) }
            guard let start = await forkStart(after: last) else { return .failure(.init("Couldn't fork it: the chat says why.")) }
            return .success((start, ""))
        }
        let messages = entries.filter { ($0.kind == .user || $0.kind == .peer) && !$0.inTurn && $0.isTurnMessage }
        let wanted = ref.lowercased()
        let found = messages.first { $0.id.uuidString.lowercased() == wanted || $0.text.lowercased() == wanted }
            ?? { let parts = messages.filter { $0.text.lowercased().contains(wanted) }; return parts.count == 1 ? parts[0] : nil }()
        guard let entry = found else { return .failure(.init("No one message matches “\(ref.prefix(80))”: give its row id (kore log), or more of its text.")) }
        guard let start = await forkStart(entry) else { return .failure(.init("Couldn't fork it: the chat says why.")) }
        return .success((start, entry.kind == .user ? entry.text : ""))
    }

    static func fromEnd(_ ref: String) -> Int? {
        let ref = ref.trimmingCharacters(in: .whitespaces)
        guard ref.hasPrefix("-"), let n = Int(ref.dropFirst()), n > 0 else { return nil }
        return n
    }

    private func scrollerMessage(_ back: Int) async -> Result<TranscriptLog.Entry, ArsenalRefusal> {
        let store = transcript
        if store.earlierAvailable, store.earlierMarks.isEmpty { await readEarlierMessages() }
        store.catchUp()
        var marks = store.messageMarks
        guard back <= marks.count else {
            return .failure(.init(marks.isEmpty ? "It has no messages to fork at yet." : "It has \(marks.count) message(s): -1 to -\(marks.count)."))
        }
        if case .earlier(let at) = marks[marks.count - back].place, store.earlierMarks.indices.contains(at) {
            await loadEarlier(turns: store.earlierMarks[at].turns)
            marks = store.messageMarks
        }
        let id: UUID?
        switch marks[max(marks.count - back, 0)].place {
        case .built(let section): id = UUID(uuidString: String(section.dropFirst(2)))
        case .held(let entry): id = entry
        case .earlier: id = nil
        }
        guard let id, let entry = store.entries.first(where: { $0.id == id }) else {
            return .failure(.init("Couldn't read that message in: fork at its text instead."))
        }
        return .success(entry)
    }
}

extension Workspace {
    package func arsenalOpenFork(_ chat: Chat, _ start: ForkStart, draft: String, model: String?, message: Bool) -> Result<Chat, ArsenalRefusal> {
        var launch: String?
        if let model {
            let known = chat.controls.models.isEmpty ? arsenalModels(chat.provider.id, caller: chat) : chat.controls.models
            switch ArsenalModels.find(model, in: known, cli: chat.provider.name) {
            case .success(let option): launch = option.id
            case .failure(let refusal): return .failure(refusal)
            }
        }
        if case .fresh = start, chat.imported != nil {
            return .failure(.init("This chat was imported: only you fork it from its start (its menu's Fork). Fork after a later message instead."))
        }
        guard let fork = fork(chat, start, text: message ? "" : draft, arsenal: false) else {
            return .failure(.init("Only you fork this chat from its start."))
        }
        if let launch, let option = fork.controls.models.first(where: { $0.id == launch }) {
            fork.setModel(option)
        } else if let launch {
            fork.startOn(model: launch, effort: nil, models: [])
        }
        return .success(fork)
    }

    package func arsenalNewChat(provider id: String, model: String?, mode: String?, under caller: Chat, quiet: Bool = false) -> Result<Chat, ArsenalRefusal> {
        let rank = caller.arsenalRank
        let cap = { (mode: String) in Chat.noFreer(mode, unreviewed: false, than: rank.id, unreviewed: rank.unreviewed) }
        guard let provider = Registry.provider(id) else { return .failure(.init("Kore runs claude or codex.")) }
        let boxCap = { (mode: String) in self.box == nil || LinkPolicy.cappedMode(mode, provider: provider.id) == mode }
        let modes = provider.modes.filter { $0.listed || $0.id == CodexModes.readOnly }
        let named = { (option: ModeOption, name: String) in option.id.lowercased() == name.lowercased() || option.label.lowercased() == name.lowercased() }
        var wanted: ModeOption?
        var plan = false
        if let mode {
            if let toggle = provider.planToggle, named(toggle, mode) {
                plan = true
            } else {
                guard let found = modes.first(where: { named($0, mode) }) else {
                    return .failure(.init("\(provider.name)'s modes: " + (modes + [provider.planToggle].compactMap { $0 }).map(\.id).joined(separator: ", ")))
                }
                guard cap(found.id) else { return .failure(.init("Only you can start a chat above your own mode.")) }
                if let box, !boxCap(found.id) {
                    return .failure(.init("A chat on \(NodeNames.name(box.alias)) starts no higher than Auto from here."))
                }
                wanted = found
            }
        }
        let capped = modes.filter { cap($0.id) }
        guard !capped.isEmpty else {
            return .failure(.init("Only you can open a \(provider.name) chat from this one: its lowest mode does more on its own than \(caller.controls.activeMode.label)."))
        }
        var launch: String?
        if let model {
            let known = arsenalModels(provider.id, caller: caller)
            guard !known.isEmpty else {
                guard box == nil else { return .failure(.init("\(provider.name) here hasn't listed its models yet: open it without a model.")) }
                ArsenalModels.fetch(provider.id, folder: folder)
                return .failure(.init("Kore is still reading \(provider.name)'s models: ask again in a moment, or open it without a model."))
            }
            switch ArsenalModels.find(model, in: known, cli: provider.name) {
            case .success(let option): launch = option.id
            case .failure(let refusal): return .failure(refusal)
            }
        }
        guard let chat = start(provider: id, model: launch, select: !quiet) else { return .failure(.init("Kore couldn't open a chat.")) }
        if wanted == nil, box != nil {
            wanted = capped.filter { boxCap($0.id) }.max { Chat.modeLevel($0.id) < Chat.modeLevel($1.id) }
        }
        if wanted == nil, !cap(chat.controls.mode) {
            wanted = capped.max { Chat.modeLevel($0.id) < Chat.modeLevel($1.id) }
        }
        if let wanted, wanted.id != chat.controls.mode { chat.setMode(wanted.id, remember: false, raises: false) }
        if plan { chat.setPlanMode(true) }
        return .success(chat)
    }

    package func arsenalForkAcross(_ chat: Chat, to provider: String, model: String?, under caller: Chat) async -> Result<Chat, ArsenalRefusal> {
        if let box { return .failure(.init("A chat on \(NodeNames.name(box.alias)) forks into its own CLI only: leave out provider.")) }
        guard let session = chat.sessionId else { return .failure(.init("Nothing to fork yet: it hasn't started.")) }
        guard !chat.status.isRunning else { return .failure(.init("It's working: fork it into \(Registry.provider(provider)?.name ?? provider) once it's idle.")) }
        let fresh: Chat
        switch arsenalNewChat(provider: provider, model: model, mode: nil, under: caller) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let chat): fresh = chat
        }
        guard let tab = tab(of: fresh) else { return .failure(.init("Kore couldn't open a chat.")) }
        if let refusal = await importChat(.session(provider: chat.provider.id, id: session), into: fresh) {
            close(tab, remember: false)
            return .failure(.init(refusal.reason ?? "Kore can't carry this chat into \(fresh.provider.name)."))
        }
        guard let carried = tab.chat, carried !== fresh else { return .failure(.init("Kore couldn't open a chat.")) }
        return .success(carried)
    }

    func arsenalModels(_ provider: String, caller: Chat) -> [ModelOption] {
        let chats = (caller.services.onBox == (box != nil) ? [caller] : []) + tabs.compactMap(\.chat)
        if let found = chats.first(where: { $0.provider.id == provider && !$0.controls.models.isEmpty }) { return found.controls.models }
        return boxModels(provider) ?? ArsenalModels.seen[provider] ?? []
    }

    package func arsenalOpen(session: String, under caller: Chat?, quiet: Bool = false) async -> Result<(chat: Chat, opened: Bool), ArsenalRefusal> {
        let wanted = session.trimmingCharacters(in: .whitespaces).lowercased()
        func lookup() -> [SessionSummary] {
            let ids = Set(ShortID.matches(wanted, in: chats.map(\.id)))
            return chats.filter { ids.contains($0.id) }
        }
        var found = lookup()
        if found.isEmpty, box != nil {
            await refresh()
            found = lookup()
        }
        guard let summary = found.first(where: { $0.id.lowercased() == wanted }) ?? (found.count == 1 ? found.first : nil) else {
            let named = found.map { "\(shortID($0.id)) \u{201C}\($0.title)\u{201D}" }.joined(separator: ", ")
            return .failure(.init(found.isEmpty ? "No past chat in \(folder.lastPathComponent) has that id." : "Several past chats match that id: \(named). Name one by its id."))
        }
        if paired != nil, boxRowPlace(summary.id) != nil { return .failure(.init("That chat is on the box: open it from History.")) }
        if box == nil, let tab = tabs.first(where: { $0.chat?.sessionId == summary.id && $0.agent == nil }), let chat = tab.chat {
            if !quiet { select(tab) }
            return .success((chat, false))
        }
        let provider = Registry.provider(for: summary.agent)
        let rank = caller?.arsenalRank
        func cap(_ mode: String) -> Bool {
            guard let rank else { return true }
            return Chat.noFreer(mode, unreviewed: false, than: rank.id, unreviewed: rank.unreviewed)
        }
        let capped = provider.modes.filter { $0.listed || $0.id == CodexModes.readOnly }.filter { cap($0.id) }
        guard !capped.isEmpty else {
            let callerMode: String = caller?.controls.activeMode.label ?? ""
            return .failure(.init("Only you can open a \(provider.name) chat from this one: its lowest mode does more on its own than \(callerMode)."))
        }
        let highest: Int? = capped.map(\.level).max().map { max($0, 1) }
        let ceiling: Int? = caller == nil ? nil : highest
        let chat: Chat
        if let box {
            guard let shown = await openBoxSession(summary, quiet: quiet, ceiling: ceiling) else {
                return .failure(.init("\(NodeNames.name(box.alias)) didn't open that chat."))
            }
            if !shown.opened { return .success((shown.chat, false)) }
            chat = shown.chat
        } else {
            if let ceiling { ModeCeilings.put(min(ModeCeilings.at(summary.id) ?? .max, ceiling), for: summary.id) }
            if quiet { openQuietly(summary) } else { open(summary) }
            guard let opened = tabs.first(where: { $0.chat?.sessionId == summary.id && $0.agent == nil })?.chat else {
                return .failure(.init("Kore couldn't open that chat."))
            }
            chat = opened
        }
        chat.arsenalByAgent = true
        let opened = chat.arsenalRank
        if let rank, !Chat.noFreer(opened.id, unreviewed: opened.unreviewed, than: rank.id, unreviewed: rank.unreviewed), let mode = capped.max(by: { Chat.modeLevel($0.id) < Chat.modeLevel($1.id) }) {
            chat.setMode(mode.id, remember: false, raises: false)
        }
        return .success((chat, true))
    }

    package func arsenalPast(fresh: Bool) async -> [SessionSummary] {
        if fresh || !loaded { await refresh() }
        return chats
    }

    package func arsenalShow(_ chat: Chat) -> Bool {
        guard let tab = tab(of: chat) else { return false }
        select(tab)
        return true
    }
}

extension ArsenalModels {
    private static var fetching: Set<String> = []

    static func fetch(_ provider: String, folder: URL) {
        guard provider == "codex", seen[provider] == nil, !fetching.contains(provider), StorylineSeams.backend == nil else { return }
        fetching.insert(provider)
        Task {
            defer { fetching.remove(provider) }
            let patience = Self.patience
            let work = Task.detached { () -> [JSONValue] in
                guard let server = try? await CodexAppServer.start(cwd: folder) else { return [] }
                let list = await withTaskCancellationHandler {
                    (try? await server.request("model/list"))?["data"]?.array ?? []
                } onCancel: {
                    Task { await server.close() }
                }
                await server.close()
                return list
            }
            let timer = Task.detached {
                try await Task.sleep(for: patience)
                work.cancel()
            }
            let list = await work.value
            timer.cancel()
            record(provider, list.compactMap { json -> ModelOption? in
                guard let id = json["id"]?.string, json["hidden"]?.bool != true else { return nil }
                let efforts = json["supportedReasoningEfforts"]?.array?.compactMap { $0["reasoningEffort"]?.string ?? $0.string }
                return ModelOption(id: id, name: json["displayName"]?.string ?? id, resolved: json["model"]?.string ?? id, efforts: efforts ?? [])
            })
        }
    }

    static let patience = Duration.seconds(10)
}
